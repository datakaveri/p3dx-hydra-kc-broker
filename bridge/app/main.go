// Command bridge replaces Kratos as Hydra's login/consent delegate,
// authenticating browsers against an external Keycloak instance instead.
//
// Flow:
//
//	Browser → Hydra → GET /iam/bridge/login?login_challenge=
//	  → Bridge initiates Keycloak OIDC (auth_code), state=login_challenge
//	Keycloak → GET /iam/bridge/login/callback?code=…&state=login_challenge
//	  → Bridge validates Keycloak ID token, checks required role
//	  → Bridge calls Hydra Admin PUT /login/accept (or /reject)
//	Hydra → GET /iam/bridge/consent?consent_challenge=
//	  → Bridge reads context.keycloak_roles set at login
//	  → Bridge calls Hydra Admin PUT /consent/accept with filtered scopes
//	Browser lands at CLI callback with Hydra auth code.
//
// Design: stateless. The Hydra login_challenge travels as OIDC `state`.
// No server-side session, no database.
//
// Environment variables:
//
//	HYDRA_ADMIN_URL             e.g. http://cs-thymus-hydra-admin:4445
//	KEYCLOAK_BROWSER_BASE_URL   e.g. https://keycloak.example.org  (browser-reachable)
//	KEYCLOAK_INTERNAL_BASE_URL  e.g. https://keycloak.example.org  (reachable from pods)
//	KEYCLOAK_TLS_VERIFY         "false" to skip TLS verification for backend Keycloak calls
//	KEYCLOAK_REALM              e.g. data-exchange
//	BRIDGE_CLIENT_ID            e.g. cs-bridge
//	BRIDGE_CLIENT_SECRET        e.g. cs-bridge-secret-poc
//	BRIDGE_CALLBACK_URL         e.g. https://172.18.1.128.sslip.io/iam/bridge/login/callback
//	                            (scheme+host used to derive Hydra's public logout URL)
//	REQUIRED_ROLE               e.g. amphora:write
package main

import (
	"crypto/tls"
	"fmt"
	"log"
	"net/http"
	"time"
)

func main() {
	cfg := loadConfig()

	kcTransport := &http.Transport{}
	if !cfg.KeycloakTLSVerify {
		kcTransport.TLSClientConfig = &tls.Config{InsecureSkipVerify: true}
	}
	kcHTTP := &http.Client{Timeout: 15 * time.Second, Transport: kcTransport}
	hydraHTTP := &http.Client{Timeout: 10 * time.Second}

	kcBrowserBase := fmt.Sprintf("%s/realms/%s", cfg.KeycloakBrowserBaseURL, cfg.KeycloakRealm)
	kcInternalBase := fmt.Sprintf("%s/realms/%s", cfg.KeycloakInternalBaseURL, cfg.KeycloakRealm)

	srv := &server{
		cfg:      cfg,
		hydra:    &hydraClient{baseURL: cfg.HydraAdminURL, http: hydraHTTP},
		kcHTTP:   kcHTTP,
		authURL:  kcBrowserBase + "/protocol/openid-connect/auth",
		tokenURL: kcInternalBase + "/protocol/openid-connect/token",
	}
	srv.jwks = newJWKSVerifier(kcInternalBase+"/protocol/openid-connect/certs", kcHTTP)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /iam/bridge/login", srv.handleLogin)
	mux.HandleFunc("GET /iam/bridge/login/callback", srv.handleLoginCallback)
	mux.HandleFunc("GET /iam/bridge/consent", srv.handleConsent)
	mux.HandleFunc("GET /iam/bridge/logout", srv.handleLogout)
	mux.HandleFunc("GET /health", srv.handleHealth)
	mux.HandleFunc("GET /iam/bridge/health", srv.handleHealth)

	log.Printf("bridge config: hydra=%s kc_token=%s kc_certs=%s kc_verify=%v logout=%s",
		cfg.HydraAdminURL, srv.tokenURL, srv.jwks.url, cfg.KeycloakTLSVerify, cfg.HydraPublicLogoutURL)
	log.Print("bridge listening on :5000")
	if err := http.ListenAndServe(":5000", mux); err != nil {
		log.Fatal(err)
	}
}
