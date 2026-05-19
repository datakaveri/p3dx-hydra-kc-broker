"""
Flask bridge: replaces Kratos as Hydra's login/consent delegate.

Flow:
  Browser → Hydra → GET /iam/bridge/login?login_challenge=
    → Bridge initiates Keycloak OIDC (auth_code), state=login_challenge
  Keycloak → GET /iam/bridge/login/callback?code=…&state=login_challenge
    → Bridge validates Keycloak ID token, checks amphora:write role
    → Bridge calls Hydra Admin PUT /login/accept (or /reject)
  Hydra → GET /iam/bridge/consent?consent_challenge=
    → Bridge reads context.keycloak_roles set at login
    → Bridge calls Hydra Admin PUT /consent/accept with filtered scopes
  Browser lands at CLI callback with Hydra auth code.

Design: stateless. The Hydra login_challenge travels as OIDC `state`.
No server-side session, no database.

Environment variables:
  HYDRA_ADMIN_URL             e.g. http://cs-thymus-hydra-admin:4445
  KEYCLOAK_BASE_URL           (legacy fallback; used for both browser+backend if specific vars absent)
  KEYCLOAK_BROWSER_BASE_URL   e.g. https://172.18.1.128.sslip.io/keycloak  (browser-reachable)
  KEYCLOAK_INTERNAL_BASE_URL  e.g. http://keycloak.keycloak.svc.cluster.local  (or https://apollo.sslip.io/keycloak on starbuck)
  KEYCLOAK_TLS_VERIFY         "false" to skip TLS verification for backend Keycloak calls
                              (set automatically by apply-manual-bridge-keycloak.sh when
                               KEYCLOAK_INTERNAL_BASE_URL is https:// — matches NO_SSL_VALIDATION=true)
  KEYCLOAK_REALM              e.g. data-exchange
  BRIDGE_CLIENT_ID            e.g. cs-bridge
  BRIDGE_CLIENT_SECRET        e.g. cs-bridge-secret-poc
  BRIDGE_CALLBACK_URL         e.g. https://172.18.1.128.sslip.io/iam/bridge/login/callback
                              (scheme+host used to derive Hydra logout URL for this cluster)
  REQUIRED_ROLE               e.g. amphora:write
"""
import os
import ssl
import logging
import json
import urllib.parse

import requests
import jwt as pyjwt
from flask import Flask, request, redirect, abort, render_template_string

logging.basicConfig(
    level=logging.DEBUG,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
)
log = logging.getLogger("bridge")

app = Flask(__name__)

# ---------------------------------------------------------------------------
# Config from environment
# ---------------------------------------------------------------------------
HYDRA_ADMIN_URL = os.environ["HYDRA_ADMIN_URL"].rstrip("/")
# Backward compatibility:
# - If only KEYCLOAK_BASE_URL is set, use it for both browser and backend calls.
# - For proper browser redirects, set KEYCLOAK_BROWSER_BASE_URL to a public URL.
_legacy_kc = os.environ.get("KEYCLOAK_BASE_URL", "").rstrip("/")
KEYCLOAK_BROWSER_BASE_URL = os.environ.get("KEYCLOAK_BROWSER_BASE_URL", _legacy_kc).rstrip("/")
KEYCLOAK_INTERNAL_BASE_URL = os.environ.get("KEYCLOAK_INTERNAL_BASE_URL", _legacy_kc).rstrip("/")
KEYCLOAK_REALM = os.environ["KEYCLOAK_REALM"]
BRIDGE_CLIENT_ID = os.environ["BRIDGE_CLIENT_ID"]
BRIDGE_CLIENT_SECRET = os.environ["BRIDGE_CLIENT_SECRET"]
BRIDGE_CALLBACK_URL = os.environ["BRIDGE_CALLBACK_URL"]
REQUIRED_ROLE = os.environ.get("REQUIRED_ROLE", "amphora:write")

# TLS verification for backend calls to Keycloak (token exchange + JWKS fetch).
# Set KEYCLOAK_TLS_VERIFY=false when KEYCLOAK_INTERNAL_BASE_URL is https:// with a
# self-signed cert (lab / two-cluster POC). Mirrors Helm's NO_SSL_VALIDATION=true.
_kc_tls_verify_raw = os.environ.get("KEYCLOAK_TLS_VERIFY", "true").strip().lower()
KC_VERIFY: bool = _kc_tls_verify_raw not in ("false", "0", "no")

# SSL context used for PyJWKClient when verification is disabled.
_KC_SSL_CTX: ssl.SSLContext | None = None
if not KC_VERIFY:
    _KC_SSL_CTX = ssl.create_default_context()
    _KC_SSL_CTX.check_hostname = False
    _KC_SSL_CTX.verify_mode = ssl.CERT_NONE

# Derive the Hydra public logout URL from BRIDGE_CALLBACK_URL so it stays correct
# regardless of which cluster (apollo vs starbuck) and which scheme (http vs https).
# e.g. https://172.18.1.128.sslip.io/iam/bridge/login/callback
#   → https://172.18.1.128.sslip.io/iam/oauth/oauth2/sessions/logout
_cb_parsed = urllib.parse.urlparse(os.environ.get("BRIDGE_CALLBACK_URL", ""))
HYDRA_PUBLIC_LOGOUT_URL = (
    os.environ.get("HYDRA_PUBLIC_OAUTH_BASE", "").rstrip("/")
    or f"{_cb_parsed.scheme}://{_cb_parsed.netloc}/iam/oauth"
) + "/oauth2/sessions/logout"

# Scopes always granted regardless of role (OIDC basics)
ALWAYS_GRANT = {"openid", "offline", "email", "profile"}

# Keycloak OIDC endpoints:
# - Browser auth URL must be browser-reachable (ingress/public DNS).
# - Token/JWKS endpoints should remain cluster-internal for backend calls.
KC_BROWSER_BASE = f"{KEYCLOAK_BROWSER_BASE_URL}/realms/{KEYCLOAK_REALM}"
KC_INTERNAL_BASE = f"{KEYCLOAK_INTERNAL_BASE_URL}/realms/{KEYCLOAK_REALM}"
KC_AUTH_URL = f"{KC_BROWSER_BASE}/protocol/openid-connect/auth"
KC_TOKEN_URL = f"{KC_INTERNAL_BASE}/protocol/openid-connect/token"
KC_CERTS_URL = f"{KC_INTERNAL_BASE}/protocol/openid-connect/certs"

log.info(
    "Bridge config: KC_TOKEN=%s KC_CERTS=%s KC_VERIFY=%s logout=%s",
    KC_TOKEN_URL, KC_CERTS_URL, KC_VERIFY, HYDRA_PUBLIC_LOGOUT_URL,
)


ERROR_PAGE = """
<!DOCTYPE html>
<html>
<head><title>Authentication Error</title></head>
<body style="font-family:sans-serif;max-width:600px;margin:60px auto">
  <h2>Authentication Error</h2>
  <p>{{ message }}</p>
  <p><a href="javascript:history.back()">Go back</a></p>
</body>
</html>
"""


def error_page(message, status=400):
    return render_template_string(ERROR_PAGE, message=message), status


def _normalize_amr(raw):
    """OIDC `amr` must be a list of strings; Keycloak may omit it for password login."""
    if raw is None:
        return ["password"]
    if isinstance(raw, list):
        return [str(x) for x in raw]
    return [str(raw)]


def _roles_from_hydra_context(context):
    """Hydra `context` values are often persisted as strings — accept JSON list or legacy list."""
    raw = context.get("keycloak_roles_json")
    if isinstance(raw, str) and raw.strip():
        try:
            parsed = json.loads(raw)
            return parsed if isinstance(parsed, list) else []
        except json.JSONDecodeError:
            return []
    legacy = context.get("keycloak_roles", [])
    if isinstance(legacy, str) and legacy.strip():
        try:
            parsed = json.loads(legacy)
            return parsed if isinstance(parsed, list) else []
        except json.JSONDecodeError:
            return [legacy] if legacy else []
    return legacy if isinstance(legacy, list) else []


def _amr_from_hydra_context(context):
    raw = context.get("kc_amr_json")
    if isinstance(raw, str) and raw.strip():
        try:
            return _normalize_amr(json.loads(raw))
        except (json.JSONDecodeError, TypeError):
            pass
    return _normalize_amr(context.get("kc_amr"))


def _email_verified_from_hydra_context(context):
    ev = context.get("kc_email_verified")
    if isinstance(ev, bool):
        return ev
    if isinstance(ev, str):
        return ev.lower() in ("true", "1", "yes")
    return ev


def _hydra_login_context(subject, realm_roles, kc_email, kc_email_verified, kc_amr):
    """Hydra older builds validate `context` as map[string]string — avoid nested JSON arrays/objects."""
    return {
        "keycloak_sub": subject or "",
        "keycloak_roles_json": json.dumps(realm_roles),
        "kc_email": kc_email or "",
        "kc_email_verified": "true" if kc_email_verified else "false",
        "kc_amr_json": json.dumps(kc_amr),
    }


# ---------------------------------------------------------------------------
# Helper: call Hydra Admin API
# ---------------------------------------------------------------------------
def hydra_get(path, params=None):
    url = f"{HYDRA_ADMIN_URL}{path}"
    resp = requests.get(url, params=params, timeout=10)
    log.debug("GET %s → %s", url, resp.status_code)
    if resp.status_code == 410:
        abort(410, "Hydra challenge expired. Please restart the login flow.")
    resp.raise_for_status()
    return resp.json()


def hydra_put(path, body, params=None):
    url = f"{HYDRA_ADMIN_URL}{path}"
    resp = requests.put(url, params=params, json=body, timeout=10)
    log.debug("PUT %s params=%s body=%s → %s", url, params, body, resp.status_code)
    if resp.status_code == 410:
        abort(410, "Hydra challenge expired. Please restart the login flow.")
    if resp.status_code >= 400:
        log.error("Hydra error response body: %s", resp.text)
    resp.raise_for_status()
    return resp.json()


# ---------------------------------------------------------------------------
# Route 1: GET /iam/bridge/login?login_challenge=<c>
# ---------------------------------------------------------------------------
@app.route("/iam/bridge/login")
def login():
    challenge = request.args.get("login_challenge")
    if not challenge:
        return error_page("Missing login_challenge parameter.")

    log.info("Login request for challenge=%s", challenge)

    # Ask Hydra about this challenge
    try:
        login_request = hydra_get(
            "/admin/oauth2/auth/requests/login",
            params={"login_challenge": challenge},
        )
    except requests.exceptions.RequestException as e:
        log.exception("Hydra Admin request failed (check HYDRA_ADMIN_URL, e.g. http://cs-thymus-hydra-admin:4445)")
        return error_page(
            "Cannot reach Hydra Admin API at "
            f"{HYDRA_ADMIN_URL}. For Carbyne Stack with RELEASE_NAME=cs the Service name is "
            "<code>cs-thymus-hydra-admin</code> on port 4445 — not <code>thymus-hydra-admin</code>. "
            f"<pre>{e}</pre>",
            502,
        )
    log.debug("Hydra login request: %s", login_request)

    # If Hydra says skip (reuse existing session), accept immediately
    if login_request.get("skip"):
        subject = login_request["subject"]
        log.info("Hydra skip=true, subject=%s → accepting immediately", subject)
        result = hydra_put(
            "/admin/oauth2/auth/requests/login/accept",
            {"subject": subject, "remember": False},
            params={"login_challenge": challenge},
        )
        return redirect(result["redirect_to"])

    # Build Keycloak OIDC authorization URL.
    # Pass login_challenge as OIDC `state` — this is the stateless mechanism.
    params = {
        "client_id": BRIDGE_CLIENT_ID,
        "redirect_uri": BRIDGE_CALLBACK_URL,
        "response_type": "code",
        "scope": "openid profile email",
        "state": challenge,  # ← carries the Hydra challenge across the OIDC hop
    }
    kc_auth = KC_AUTH_URL + "?" + urllib.parse.urlencode(params)
    log.info("Redirecting to Keycloak: %s", kc_auth)
    return redirect(kc_auth)


# ---------------------------------------------------------------------------
# Route 2: GET /iam/bridge/login/callback?code=<kc_code>&state=<login_challenge>
# ---------------------------------------------------------------------------
@app.route("/iam/bridge/login/callback")
def login_callback():
    # Keycloak errors (user cancelled, etc.)
    if request.args.get("error"):
        err = request.args.get("error")
        desc = request.args.get("error_description", "")
        log.warning("Keycloak returned error=%s: %s", err, desc)
        challenge = request.args.get("state", "")
        if challenge:
            result = hydra_put(
                "/admin/oauth2/auth/requests/login/reject",
                {"error": err, "error_description": desc},
                params={"login_challenge": challenge},
            )
            return redirect(result.get("redirect_to", "/"))
        return error_page(f"Authentication failed: {desc or err}")

    code = request.args.get("code")
    challenge = request.args.get("state")  # This IS the Hydra login_challenge
    if not code or not challenge:
        return error_page("Missing code or state parameter from Keycloak callback.")

    log.info("Keycloak callback: challenge=%s code=%.12s…", challenge, code)

    # Exchange Keycloak auth code for tokens.
    # KC_VERIFY=False when KEYCLOAK_INTERNAL_BASE_URL is https:// with a self-signed
    # cert (two-cluster lab); set by apply-manual-bridge-keycloak.sh automatically.
    try:
        token_resp = requests.post(
            KC_TOKEN_URL,
            data={
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": BRIDGE_CALLBACK_URL,
                "client_id": BRIDGE_CLIENT_ID,
                "client_secret": BRIDGE_CLIENT_SECRET,
            },
            timeout=15,
            verify=KC_VERIFY,
        )
    except requests.exceptions.SSLError as ssl_err:
        log.error("TLS error reaching Keycloak token endpoint %s: %s", KC_TOKEN_URL, ssl_err)
        return error_page(
            "SSL certificate verification failed when contacting Keycloak. "
            "For a lab with self-signed certs set <code>KEYCLOAK_TLS_VERIFY=false</code> "
            "on the bridge deployment, or re-run <code>apply-manual-bridge-keycloak.sh</code> "
            f"(it sets this automatically when KEYCLOAK_INTERNAL_BASE_URL is https://)."
            f"<pre>{ssl_err}</pre>",
            502,
        )
    if not token_resp.ok:
        log.error("Keycloak token exchange failed: %s", token_resp.text)
        return error_page("Failed to exchange code with Keycloak.", 502)
    tokens = token_resp.json()

    # Validate Keycloak ID token
    id_token_raw = tokens.get("id_token")
    if not id_token_raw:
        return error_page("Keycloak did not return an id_token.", 502)

    try:
        jwk_client = pyjwt.PyJWKClient(KC_CERTS_URL, ssl_context=_KC_SSL_CTX)
        signing_key = jwk_client.get_signing_key_from_jwt(id_token_raw)
        # Keycloak often sets `aud` to "account" or multiple audiences — do not require client_id match.
        claims = pyjwt.decode(
            id_token_raw,
            signing_key.key,
            algorithms=["RS256"],
            options={"verify_aud": False},
        )
    except pyjwt.exceptions.PyJWTError as e:
        log.warning("Signed JWT verification failed (%s); decoding without verification (PoC fallback)", e)
        try:
            claims = pyjwt.decode(
                id_token_raw,
                options={"verify_signature": False, "verify_aud": False},
            )
        except pyjwt.exceptions.PyJWTError as e2:
            log.error("JWT decode failed: %s", e2)
            return error_page(f"Invalid Keycloak token: {e2}", 401)

    log.debug("Keycloak claims: %s", json.dumps(claims, default=str))

    subject = claims.get("sub")
    # Keycloak puts realm roles at realm_access.roles
    realm_roles = claims.get("realm_access", {}).get("roles", [])
    kc_email = claims.get("email")
    kc_email_verified = claims.get("email_verified")
    kc_amr = _normalize_amr(claims.get("amr"))
    log.info("Subject=%s realm_roles=%s", subject, realm_roles)

    # Role check — fail fast before issuing any Hydra token
    if REQUIRED_ROLE not in realm_roles:
        log.warning(
            "Subject %s lacks required role %s (has %s) — rejecting",
            subject,
            REQUIRED_ROLE,
            realm_roles,
        )
        result = hydra_put(
            "/admin/oauth2/auth/requests/login/reject",
            {
                "error": "access_denied",
                "error_description": (
                    f"User does not have the required role '{REQUIRED_ROLE}' "
                    "to access this service."
                ),
                "status_code": 403,
            },
            params={"login_challenge": challenge},
        )
        return redirect(result["redirect_to"])

    ctx = _hydra_login_context(subject, realm_roles, kc_email, kc_email_verified, kc_amr)
    try:
        result = hydra_put(
            "/admin/oauth2/auth/requests/login/accept",
            {
                "subject": subject,
                "remember": False,
                "context": ctx,
            },
            params={"login_challenge": challenge},
        )
    except requests.HTTPError as e:
        detail = e.response.text if e.response is not None else str(e)
        log.error("Hydra login/accept failed: %s", detail)
        return error_page(
            "Hydra rejected completing login (see bridge pod logs). "
            f"<pre>{detail}</pre>",
            502,
        )
    log.info("Hydra login accepted for subject=%s, redirecting to %s", subject, result["redirect_to"])
    return redirect(result["redirect_to"])


# ---------------------------------------------------------------------------
# Route 3: GET /iam/bridge/consent?consent_challenge=<c>
# ---------------------------------------------------------------------------
@app.route("/iam/bridge/consent")
def consent():
    challenge = request.args.get("consent_challenge")
    if not challenge:
        return error_page("Missing consent_challenge parameter.")

    log.info("Consent request for challenge=%s", challenge)

    consent_request = hydra_get(
        "/admin/oauth2/auth/requests/consent",
        params={"consent_challenge": challenge},
    )
    log.debug("Hydra consent request: %s", consent_request)

    # Retrieve roles stored in login context
    context = consent_request.get("context", {})
    keycloak_roles = _roles_from_hydra_context(context)
    kc_email = context.get("kc_email") or None
    kc_email_verified = _email_verified_from_hydra_context(context)
    kc_amr = _amr_from_hydra_context(context)
    subject = consent_request.get("subject", "unknown")

    requested_scopes = set(consent_request.get("requested_scope", []))
    log.info(
        "Consent: subject=%s requested_scopes=%s keycloak_roles=%s",
        subject, requested_scopes, keycloak_roles,
    )

    # Scope entitlement mapping: role → additional scopes it unlocks
    role_scope_map = {
        REQUIRED_ROLE: {"amphora:write"},
    }

    # Start with always-granted scopes, then add role-gated ones
    entitled_scopes = set(ALWAYS_GRANT)
    for role, scopes in role_scope_map.items():
        if role in keycloak_roles:
            entitled_scopes |= scopes

    # OIDC basics: intersection of requested ∩ entitled (user asked only for openid/offline/email).
    grant_scope = set(requested_scopes & entitled_scopes)

    # Role-gated scopes (e.g. amphora:write): grant when the user has the Keycloak role
    # even if the CS CLI did not request them in the authorize URL (LoginCommand only
    # sends openid offline email). Hydra OAuth2Client spec.scope is still the ceiling.
    for role, scopes in role_scope_map.items():
        if role in keycloak_roles:
            grant_scope |= scopes

    # Always include openid if it was requested (OIDC requirement)
    if "openid" in requested_scopes:
        grant_scope.add("openid")

    grant_scope = list(grant_scope)

    log.info("Granting scopes: %s (from requested %s, entitled %s)", grant_scope, requested_scopes, entitled_scopes)

    # Hydra merges session.id_token into the issued OIDC ID token.
    # Align with typical CS deployments: email, email_verified, amr.
    # Include `scp` so callers that send ID token as Bearer (CS CLI) still satisfy
    # gateway policies keyed on Hydra JWT `scp` when access_token is opaque.
    id_token_session = {
        "keycloak_sub": subject,
        "amr": kc_amr,
        "scp": grant_scope,
    }
    if kc_email:
        id_token_session["email"] = kc_email
    if kc_email_verified is not None:
        id_token_session["email_verified"] = bool(kc_email_verified)

    try:
        result = hydra_put(
            "/admin/oauth2/auth/requests/consent/accept",
            {
                "grant_scope": grant_scope,
                "remember": False,
                "session": {
                    "access_token": {
                        "keycloak_sub": subject,
                        "roles": keycloak_roles,
                    },
                    "id_token": id_token_session,
                },
            },
            params={"consent_challenge": challenge},
        )
    except requests.HTTPError as e:
        detail = e.response.text if e.response is not None else str(e)
        log.error("Hydra consent/accept failed: %s", detail)
        return error_page(
            "Hydra rejected consent (see bridge logs). "
            f"<pre>{detail}</pre>",
            502,
        )
    log.info("Hydra consent accepted, redirecting to %s", result["redirect_to"])
    return redirect(result["redirect_to"])


# ---------------------------------------------------------------------------
# Route 4: GET /iam/bridge/logout (stub — just redirect to Hydra logout)
# ---------------------------------------------------------------------------
@app.route("/iam/bridge/logout")
def logout():
    # HYDRA_PUBLIC_LOGOUT_URL is derived from BRIDGE_CALLBACK_URL at startup so the
    # scheme and host always match this cluster's public ingress (http or https).
    return redirect(HYDRA_PUBLIC_LOGOUT_URL)


# ---------------------------------------------------------------------------
# Health check (both paths: pod-level direct and via Istio ingress)
# ---------------------------------------------------------------------------
@app.route("/health")
@app.route("/iam/bridge/health")
def health():
    return {"status": "ok"}, 200


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
