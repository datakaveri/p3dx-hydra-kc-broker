#!/usr/bin/env bash
# Sync the bridge's callback URL onto your external Keycloak's cs-bridge client
# (Keycloak Admin API — not a Kubernetes resource, so this can't be a Helm release).
# Run after `helmfile sync` has deployed the bridge (helmfile.d/0085.bridge.yaml).
#
# Prerequisites:
#   - Thymus + bridge deployed via `helmfile sync`
#     (helmfile.d/0080.thymus.bridge.yaml, helmfile.d/0085.bridge.yaml)
#   - An external Keycloak instance with realm KEYCLOAK_REALM and client cs-bridge already set up
#   - jq and curl
#
# Usage:
#   export PUBLIC_SCHEME=https                          # or http
#   export PUBLIC_FQDN=172.18.1.128.sslip.io
#   export KEYCLOAK_ADMIN_BASE_URL=http://localhost:8080     # reachable from wherever this script runs
#   export KEYCLOAK_ADMIN_PASSWORD=...
#   ./scripts/apply-manual-bridge-keycloak.sh
#
# Register a second cluster's callback URL on the same cs-bridge client:
#   export KEYCLOAK_EXTRA_REDIRECT_URIS="${PUBLIC_SCHEME}://${STARBUCK_FQDN}/iam/bridge/login/callback"
#   ./scripts/apply-manual-bridge-keycloak.sh
#
set -euo pipefail

: "${PUBLIC_SCHEME:=http}"
: "${PUBLIC_FQDN:?Set PUBLIC_FQDN (e.g. 172.18.x.x.sslip.io)}"
: "${KEYCLOAK_REALM:=data-exchange}"
KEYCLOAK_ADMIN_BASE_URL="${KEYCLOAK_ADMIN_BASE_URL:?Set KEYCLOAK_ADMIN_BASE_URL to your Keycloak Admin API, reachable from this shell}"
PUBLIC_BASE="${PUBLIC_SCHEME}://${PUBLIC_FQDN}"
BRIDGE_KC_REDIRECT="${PUBLIC_BASE}/iam/bridge/login/callback"

log() { echo -e "\033[1;36m[bridge-keycloak] $*\033[0m"; }

if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  log "WARN: need jq + curl to patch Keycloak; add Valid Redirect URI in UI: ${BRIDGE_KC_REDIRECT}"
  exit 0
fi

admin="${KEYCLOAK_ADMIN:-admin}"
admin_pw="${KEYCLOAK_ADMIN_PASSWORD:?Set KEYCLOAK_ADMIN_PASSWORD for your Keycloak admin user}"
curl_insecure=()
[[ "${KEYCLOAK_ADMIN_INSECURE:-}" == "1" ]] && curl_insecure=(-k)

log "Keycloak Admin API (${KEYCLOAK_ADMIN_BASE_URL}): ensure client cs-bridge allows redirect_uri ${BRIDGE_KC_REDIRECT}${KEYCLOAK_EXTRA_REDIRECT_URIS:+ + extras (${KEYCLOAK_EXTRA_REDIRECT_URIS})}"

tok_resp="$(curl -sS "${curl_insecure[@]}" --max-time 30 -X POST "${KEYCLOAK_ADMIN_BASE_URL}/realms/master/protocol/openid-connect/token" \
  -d "grant_type=password" \
  -d "client_id=admin-cli" \
  -d "username=${admin}" \
  -d "password=${admin_pw}")"
token="$(printf '%s' "${tok_resp}" | jq -er .access_token 2>/dev/null)" || {
  log "WARN: no admin token ($(printf '%.120s' "${tok_resp}")) — add redirect URI manually: ${BRIDGE_KC_REDIRECT}"
  exit 0
}

cid="$(curl -sS "${curl_insecure[@]}" --max-time 30 -H "Authorization: Bearer ${token}" \
  "${KEYCLOAK_ADMIN_BASE_URL}/admin/realms/${KEYCLOAK_REALM}/clients?clientId=cs-bridge" | jq -er '.[0].id' 2>/dev/null)" || {
  log "WARN: cs-bridge client not found in realm ${KEYCLOAK_REALM}"
  exit 0
}

cur="$(curl -sS "${curl_insecure[@]}" --max-time 30 -H "Authorization: Bearer ${token}" "${KEYCLOAK_ADMIN_BASE_URL}/admin/realms/${KEYCLOAK_REALM}/clients/${cid}")"
merged="$(printf '%s' "${cur}" | jq --arg r "${BRIDGE_KC_REDIRECT}" --arg extras "${KEYCLOAK_EXTRA_REDIRECT_URIS:-}" '
  ($extras | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $extraArr |
  .redirectUris |= (. + [$r] + $extraArr | unique)
')"
put_code="$(curl -sS "${curl_insecure[@]}" -o /dev/null -w "%{http_code}" --max-time 30 -X PUT \
  -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
  -d "${merged}" "${KEYCLOAK_ADMIN_BASE_URL}/admin/realms/${KEYCLOAK_REALM}/clients/${cid}")"
if [[ "${put_code}" != "204" && "${put_code}" != "200" ]]; then
  log "WARN: Keycloak client PUT returned HTTP ${put_code} — verify Valid Redirect URIs include ${BRIDGE_KC_REDIRECT}"
else
  log "Done."
fi
