package main

import (
	"errors"
	"fmt"
	"html"
	"log"
	"net/http"
	"net/url"
	"strings"
)

type server struct {
	cfg      Config
	hydra    *hydraClient
	kcHTTP   *http.Client
	jwks     *jwksVerifier
	authURL  string
	tokenURL string
}

const errorPageTmpl = `<!DOCTYPE html>
<html>
<head><title>Authentication Error</title></head>
<body style="font-family:sans-serif;max-width:600px;margin:60px auto">
  <h2>Authentication Error</h2>
  <p>%s</p>
  <p><a href="javascript:history.back()">Go back</a></p>
</body>
</html>`

func errorPage(w http.ResponseWriter, status int, message string) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(status)
	fmt.Fprintf(w, errorPageTmpl, message)
}

func redirectTo(w http.ResponseWriter, r *http.Request, result map[string]any) {
	target, _ := result["redirect_to"].(string)
	http.Redirect(w, r, target, http.StatusFound)
}

// hydraError renders the right response for a Hydra Admin API failure:
// an expired challenge is a 410 the user can recover from by restarting
// the flow; anything else is a bridge/Hydra-side 502.
func hydraError(w http.ResponseWriter, prefix string, err error) {
	log.Printf("%s: %v", prefix, err)
	var expired hydraChallengeExpiredError
	if errors.As(err, &expired) {
		errorPage(w, http.StatusGone, expired.Error())
		return
	}
	errorPage(w, http.StatusBadGateway, fmt.Sprintf("%s. <pre>%s</pre>", prefix, html.EscapeString(err.Error())))
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}

// ---------------------------------------------------------------------------
// Route 1: GET /iam/bridge/login?login_challenge=<c>
// ---------------------------------------------------------------------------
func (s *server) handleLogin(w http.ResponseWriter, r *http.Request) {
	challenge := r.URL.Query().Get("login_challenge")
	if challenge == "" {
		errorPage(w, http.StatusBadRequest, "Missing login_challenge parameter.")
		return
	}
	log.Printf("login request challenge=%s", challenge)

	loginReq, err := s.hydra.get("/admin/oauth2/auth/requests/login", url.Values{"login_challenge": {challenge}})
	if err != nil {
		log.Printf("hydra admin request failed: %v", err)
		errorPage(w, http.StatusBadGateway, fmt.Sprintf(
			"Cannot reach Hydra Admin API at %s. For Carbyne Stack with RELEASE_NAME=cs the Service name is "+
				"<code>cs-thymus-hydra-admin</code> on port 4445 &mdash; not <code>thymus-hydra-admin</code>. "+
				"<pre>%s</pre>",
			html.EscapeString(s.cfg.HydraAdminURL), html.EscapeString(err.Error())))
		return
	}

	if skip, _ := loginReq["skip"].(bool); skip {
		subject, _ := loginReq["subject"].(string)
		log.Printf("hydra skip=true subject=%s -> accepting immediately", subject)
		result, err := s.hydra.put("/admin/oauth2/auth/requests/login/accept",
			url.Values{"login_challenge": {challenge}},
			map[string]any{"subject": subject, "remember": false})
		if err != nil {
			hydraError(w, "Hydra rejected completing login", err)
			return
		}
		redirectTo(w, r, result)
		return
	}

	// Pass login_challenge as OIDC `state` — this is the stateless mechanism
	// that carries the Hydra challenge across the Keycloak hop.
	params := url.Values{
		"client_id":     {s.cfg.BridgeClientID},
		"redirect_uri":  {s.cfg.BridgeCallbackURL},
		"response_type": {"code"},
		"scope":         {"openid profile email"},
		"state":         {challenge},
	}
	kcAuth := s.authURL + "?" + params.Encode()
	log.Printf("redirecting to keycloak: %s", kcAuth)
	http.Redirect(w, r, kcAuth, http.StatusFound)
}

// ---------------------------------------------------------------------------
// Route 2: GET /iam/bridge/login/callback?code=<kc_code>&state=<login_challenge>
// ---------------------------------------------------------------------------
func (s *server) handleLoginCallback(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()

	if kcErr := q.Get("error"); kcErr != "" {
		desc := q.Get("error_description")
		log.Printf("keycloak returned error=%s: %s", kcErr, desc)
		challenge := q.Get("state")
		if challenge == "" {
			errorPage(w, http.StatusBadRequest, fmt.Sprintf("Authentication failed: %s", html.EscapeString(firstNonEmpty(desc, kcErr))))
			return
		}
		result, err := s.hydra.put("/admin/oauth2/auth/requests/login/reject",
			url.Values{"login_challenge": {challenge}},
			map[string]any{"error": kcErr, "error_description": desc})
		if err != nil {
			hydraError(w, "Hydra rejected the reject request", err)
			return
		}
		redirectTo(w, r, result)
		return
	}

	code := q.Get("code")
	challenge := q.Get("state") // this IS the Hydra login_challenge
	if code == "" || challenge == "" {
		errorPage(w, http.StatusBadRequest, "Missing code or state parameter from Keycloak callback.")
		return
	}
	log.Printf("keycloak callback challenge=%s", challenge)

	tokens, err := s.exchangeCode(code)
	if err != nil {
		if isTLSError(err) {
			errorPage(w, http.StatusBadGateway, fmt.Sprintf(
				"SSL certificate verification failed when contacting Keycloak. "+
					"For a lab with self-signed certs set <code>KEYCLOAK_TLS_VERIFY=false</code> "+
					"on the bridge deployment, or re-run <code>apply-manual-bridge-keycloak.sh</code> "+
					"(it sets this automatically when KEYCLOAK_INTERNAL_BASE_URL is https://). "+
					"<pre>%s</pre>", html.EscapeString(err.Error())))
			return
		}
		log.Printf("keycloak token exchange failed: %v", err)
		errorPage(w, http.StatusBadGateway, "Failed to exchange code with Keycloak.")
		return
	}

	idToken, _ := tokens["id_token"].(string)
	if idToken == "" {
		errorPage(w, http.StatusBadGateway, "Keycloak did not return an id_token.")
		return
	}

	claims, err := s.jwks.verify(idToken)
	if err != nil {
		log.Printf("id_token verification failed: %v", err)
		errorPage(w, http.StatusUnauthorized, fmt.Sprintf("Invalid Keycloak token: %s", html.EscapeString(err.Error())))
		return
	}

	subject, _ := claims["sub"].(string)
	realmRoles := extractRealmRoles(claims)
	kcEmail, _ := claims["email"].(string)
	kcEmailVerified, _ := claims["email_verified"].(bool)
	kcAMR := normalizeAMR(claims["amr"])
	log.Printf("subject=%s realm_roles=%v", subject, realmRoles)

	if !contains(realmRoles, s.cfg.RequiredRole) {
		log.Printf("subject %s lacks required role %s (has %v) — rejecting", subject, s.cfg.RequiredRole, realmRoles)
		result, err := s.hydra.put("/admin/oauth2/auth/requests/login/reject",
			url.Values{"login_challenge": {challenge}},
			map[string]any{
				"error":             "access_denied",
				"error_description": fmt.Sprintf("User does not have the required role '%s' to access this service.", s.cfg.RequiredRole),
				"status_code":       403,
			})
		if err != nil {
			hydraError(w, "Hydra rejected the reject request", err)
			return
		}
		redirectTo(w, r, result)
		return
	}

	ctx := hydraLoginContext(subject, realmRoles, kcEmail, kcEmailVerified, kcAMR)
	result, err := s.hydra.put("/admin/oauth2/auth/requests/login/accept",
		url.Values{"login_challenge": {challenge}},
		map[string]any{"subject": subject, "remember": false, "context": ctx})
	if err != nil {
		hydraError(w, "Hydra rejected completing login (see bridge pod logs)", err)
		return
	}
	log.Printf("hydra login accepted for subject=%s", subject)
	redirectTo(w, r, result)
}

func (s *server) exchangeCode(code string) (map[string]any, error) {
	form := url.Values{
		"grant_type":    {"authorization_code"},
		"code":          {code},
		"redirect_uri":  {s.cfg.BridgeCallbackURL},
		"client_id":     {s.cfg.BridgeClientID},
		"client_secret": {s.cfg.BridgeClientSecret},
	}
	req, err := http.NewRequest(http.MethodPost, s.tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")

	resp, err := s.kcHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	var out map[string]any
	if err := decodeJSON(resp, &out); err != nil {
		return nil, err
	}
	if resp.StatusCode >= 300 {
		return nil, fmt.Errorf("keycloak token endpoint returned %d", resp.StatusCode)
	}
	return out, nil
}

func isTLSError(err error) bool {
	msg := err.Error()
	return strings.Contains(msg, "x509") || strings.Contains(msg, "tls:") || strings.Contains(msg, "certificate")
}

// ---------------------------------------------------------------------------
// Route 3: GET /iam/bridge/consent?consent_challenge=<c>
// ---------------------------------------------------------------------------
func (s *server) handleConsent(w http.ResponseWriter, r *http.Request) {
	challenge := r.URL.Query().Get("consent_challenge")
	if challenge == "" {
		errorPage(w, http.StatusBadRequest, "Missing consent_challenge parameter.")
		return
	}
	log.Printf("consent request challenge=%s", challenge)

	consentReq, err := s.hydra.get("/admin/oauth2/auth/requests/consent", url.Values{"consent_challenge": {challenge}})
	if err != nil {
		hydraError(w, "Cannot reach Hydra Admin API", err)
		return
	}

	context, _ := consentReq["context"].(map[string]any)
	keycloakRoles := rolesFromContext(context)
	kcEmail, _ := context["kc_email"].(string)
	kcEmailVerified := emailVerifiedFromContext(context)
	kcAMR := amrFromContext(context)
	subject, _ := consentReq["subject"].(string)
	if subject == "" {
		subject = "unknown"
	}

	requestedScopes := toStringSet(consentReq["requested_scope"])
	log.Printf("consent subject=%s requested_scopes=%v keycloak_roles=%v", subject, requestedScopes.slice(), keycloakRoles)

	// Scope entitlement mapping: role → additional scopes it unlocks.
	roleScopeMap := map[string][]string{s.cfg.RequiredRole: {"amphora:write"}}

	entitled := newStringSet("openid", "offline", "email", "profile")
	for role, scopes := range roleScopeMap {
		if contains(keycloakRoles, role) {
			entitled.addAll(scopes)
		}
	}

	// OIDC basics: intersection of requested ∩ entitled. Role-gated scopes
	// are granted whenever the user has the role, even if the CS CLI didn't
	// request them explicitly — Hydra's OAuth2Client spec.scope is still
	// the ceiling.
	grant := requestedScopes.intersect(entitled)
	for role, scopes := range roleScopeMap {
		if contains(keycloakRoles, role) {
			grant.addAll(scopes)
		}
	}
	if requestedScopes.has("openid") {
		grant.add("openid")
	}
	grantScope := grant.slice()

	log.Printf("granting scopes=%v (requested=%v entitled=%v)", grantScope, requestedScopes.slice(), entitled.slice())

	// Hydra merges session.id_token into the issued OIDC ID token. Include
	// `scp` so callers that send the ID token as a Bearer token still
	// satisfy gateway policies keyed on Hydra JWT `scp` when access_token
	// is opaque.
	idTokenSession := map[string]any{
		"keycloak_sub": subject,
		"amr":          kcAMR,
		"scp":          grantScope,
	}
	if kcEmail != "" {
		idTokenSession["email"] = kcEmail
	}
	if kcEmailVerified != nil {
		idTokenSession["email_verified"] = *kcEmailVerified
	}

	result, err := s.hydra.put("/admin/oauth2/auth/requests/consent/accept",
		url.Values{"consent_challenge": {challenge}},
		map[string]any{
			"grant_scope": grantScope,
			"remember":    false,
			"session": map[string]any{
				"access_token": map[string]any{
					"keycloak_sub": subject,
					"roles":        keycloakRoles,
				},
				"id_token": idTokenSession,
			},
		})
	if err != nil {
		hydraError(w, "Hydra rejected consent (see bridge logs)", err)
		return
	}
	log.Printf("hydra consent accepted, redirecting to %v", result["redirect_to"])
	redirectTo(w, r, result)
}

// ---------------------------------------------------------------------------
// Route 4: GET /iam/bridge/logout (stub — just redirect to Hydra logout)
// ---------------------------------------------------------------------------
func (s *server) handleLogout(w http.ResponseWriter, r *http.Request) {
	http.Redirect(w, r, s.cfg.HydraPublicLogoutURL, http.StatusFound)
}

// ---------------------------------------------------------------------------
// Health check (both paths: pod-level direct and via Istio ingress)
// ---------------------------------------------------------------------------
func (s *server) handleHealth(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	w.Write([]byte(`{"status":"ok"}`))
}
