#!/usr/bin/env bash
# Apply Keycloak + Flask bridge after `helmfile sync` from the repository root.
#
# Prerequisites:
#   - Thymus deployed via carbynestack/deployments/helmfile.d/0080.thymus.bridge.yaml
#   - kubectl context pointing at target cluster
#   - jq and curl (Keycloak Admin API: sync cs-bridge Valid Redirect URIs to PUBLIC_BASE)
#   - kind only: docker + kind load docker-image cs-bridge:latest --name <cluster>
#
# Usage:
#   export PUBLIC_SCHEME=https          # or http
#   export PUBLIC_FQDN=172.18.1.128.sslip.io
#   export RELEASE_NAME=cs              # same as helmfile (Hydra Admin Service = ${RELEASE_NAME}-thymus-hydra-admin)
#   ./scripts/apply-manual-bridge-keycloak.sh
#
# Two kind clusters + ONE Keycloak (deploy KC only on apollo; bridge on both).
# Replace https / http consistently with PUBLIC_SCHEME everywhere.
#
# On apollo (Keycloak runs here — do NOT set SKIP_KEYCLOAK):
#   PUBLIC_SCHEME=http|https CLUSTER_NAME=apollo PUBLIC_FQDN=<apollo ingress *.sslip.io>
#
# On starbuck (Hydra + bridge only):
#   SKIP_KEYCLOAK=1 CLUSTER_NAME=starbuck
#   PUBLIC_SCHEME=(same scheme as PROTOCOL / public URLs — https or http)
#   PUBLIC_FQDN=<starbuck ingress *.sslip.io>
#   KEYCLOAK_BROWSER_BASE_URL="${PUBLIC_SCHEME}://${APOLLO_FQDN}/keycloak"
#   KEYCLOAK_INTERNAL_BASE_URL="${PUBLIC_SCHEME}://${APOLLO_FQDN}/keycloak"
#   # Starbuck pods call Keycloak on apollo via the public ingress (no KC in-cluster on follower).
#
# Then register BOTH bridges' redirect URIs on realm data-exchange client cs-bridge:
#   kubectl config use-context kind-apollo
#   export PUBLIC_SCHEME=? PUBLIC_FQDN="${APOLLO_FQDN}"
#   export KEYCLOAK_EXTRA_REDIRECT_URIS="${PUBLIC_SCHEME}://${STARBUCK_FQDN}/iam/bridge/login/callback"
#   SYNC_KEYCLOAK_REDIRECTS_ONLY=1 ./scripts/apply-manual-bridge-keycloak.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OVERLAY="${ROOT}/carbynestack/deployments/overlay"
CLUSTER_NAME="${CLUSTER_NAME:-}"
RELEASE_NAME="${RELEASE_NAME:-cs}"

log() { echo -e "\033[1;36m[bridge-overlay] $*\033[0m"; }

: "${PUBLIC_SCHEME:=http}"
: "${PUBLIC_FQDN:?Set PUBLIC_FQDN (e.g. 172.18.x.x.sslip.io)}"
PUBLIC_BASE="${PUBLIC_SCHEME}://${PUBLIC_FQDN}"
BRIDGE_KC_REDIRECT="${PUBLIC_BASE}/iam/bridge/login/callback"

# Keycloak realm JSON is imported once at startup with sample redirect URIs. The bridge sends
# redirect_uri=BRIDGE_KC_REDIRECT; Keycloak requires an exact match in the cs-bridge client.
sync_keycloak_cs_bridge_redirect_uri() {
  if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    log "WARN: need jq + curl to patch Keycloak; add Valid Redirect URI in UI: ${BRIDGE_KC_REDIRECT}"
    return 0
  fi
  local admin="${KEYCLOAK_ADMIN:-admin}"
  local admin_pw="${KEYCLOAK_ADMIN_PASSWORD:-admin-poc-secret}"
  local pf_port="${KEYCLOAK_PF_PORT:-18090}"
  log "Keycloak Admin API: ensure client cs-bridge allows redirect_uri ${BRIDGE_KC_REDIRECT}${KEYCLOAK_EXTRA_REDIRECT_URIS:+ + extras (${KEYCLOAK_EXTRA_REDIRECT_URIS})}"
  kubectl -n keycloak port-forward svc/keycloak "${pf_port}:80" >/dev/null 2>&1 &
  local pf_pid=$!
  sleep 2
  local kc="http://127.0.0.1:${pf_port}"
  local tok_resp token cid cur merged
  set +e
  tok_resp="$(curl -sS --max-time 30 -X POST "${kc}/realms/master/protocol/openid-connect/token" \
    -d "grant_type=password" \
    -d "client_id=admin-cli" \
    -d "username=${admin}" \
    -d "password=${admin_pw}" 2>&1)"
  local c_err=$?
  if [[ "${c_err}" -ne 0 ]]; then
    log "WARN: Keycloak token request failed (${tok_resp}) — add redirect URI manually: ${BRIDGE_KC_REDIRECT}"
    kill "${pf_pid}" 2>/dev/null || true
    wait "${pf_pid}" 2>/dev/null || true
    set -e
    return 0
  fi
  token="$(printf '%s' "${tok_resp}" | jq -er .access_token 2>/dev/null)" || token=""
  if [[ -z "${token}" ]]; then
    log "WARN: no admin token ($(printf '%.120s' "${tok_resp}")) — add redirect URI manually: ${BRIDGE_KC_REDIRECT}"
    kill "${pf_pid}" 2>/dev/null || true
    wait "${pf_pid}" 2>/dev/null || true
    set -e
    return 0
  fi
  cid="$(curl -sS --max-time 30 -H "Authorization: Bearer ${token}" \
    "${kc}/admin/realms/data-exchange/clients?clientId=cs-bridge" | jq -er '.[0].id' 2>/dev/null)" || cid=""
  if [[ -z "${cid}" ]]; then
    log "WARN: cs-bridge client not found in realm data-exchange"
    kill "${pf_pid}" 2>/dev/null || true
    wait "${pf_pid}" 2>/dev/null || true
    set -e
    return 0
  fi
  cur="$(curl -sS --max-time 30 -H "Authorization: Bearer ${token}" "${kc}/admin/realms/data-exchange/clients/${cid}")"
  merged="$(printf '%s' "${cur}" | jq --arg r "${BRIDGE_KC_REDIRECT}" --arg extras "${KEYCLOAK_EXTRA_REDIRECT_URIS:-}" '
    ($extras | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $extraArr |
    .redirectUris |= (. + [$r] + $extraArr | unique)
  ')"
  put_code="$(curl -sS -o /dev/null -w "%{http_code}" --max-time 30 -X PUT \
    -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    -d "${merged}" "${kc}/admin/realms/data-exchange/clients/${cid}")"
  if [[ "${put_code}" != "204" && "${put_code}" != "200" ]]; then
    log "WARN: Keycloak client PUT returned HTTP ${put_code} — verify Valid Redirect URIs include ${BRIDGE_KC_REDIRECT}"
  fi
  kill "${pf_pid}" 2>/dev/null || true
  wait "${pf_pid}" 2>/dev/null || true
  set -e
}

log "PUBLIC_BASE=${PUBLIC_BASE}"

if [[ "${SYNC_KEYCLOAK_REDIRECTS_ONLY:-}" == "1" ]]; then
  sync_keycloak_cs_bridge_redirect_uri
  log "Done (Keycloak cs-bridge redirect URIs only)."
  exit 0
fi

SKIP_KEYCLOAK="${SKIP_KEYCLOAK:-}"
if [[ "${SKIP_KEYCLOAK}" == "1" ]]; then
  log "SKIP_KEYCLOAK=1 — not deploying Keycloak on this cluster (use shared IdP URL overrides below)"
else
  log "Creating keycloak namespace + Istio injection label"
  kubectl create namespace keycloak --dry-run=client -o yaml | kubectl apply -f -
  kubectl label namespace keycloak istio-injection=enabled --overwrite

  log "Applying Keycloak manifests from carbynestack/deployments/overlay/"
  kubectl apply -f "${OVERLAY}/keycloak.yaml"

  log "Waiting for Keycloak Deployment"
  kubectl -n keycloak rollout status deployment/keycloak --timeout=300s

  # TLS terminates at Istio/Knative; Keycloak listens on plain HTTP inside the mesh.
  # Without trusting X-Forwarded-* + an explicit public hostname, OIDC emits wrong redirects.
  # KC_HOSTNAME must be the host only (no scheme). Passing http://... or https://... makes
  # Keycloak build URLs like http://http//host/... and the browser shows "can't connect to http".
  log "Keycloak proxy + hostname: KC_PROXY_HEADERS=xforwarded, KC_HOSTNAME=${PUBLIC_FQDN} (scheme from X-Forwarded-Proto → ${PUBLIC_SCHEME})"
  kubectl -n keycloak set env deployment/keycloak \
    KC_PROXY_HEADERS=xforwarded \
    KC_HOSTNAME="${PUBLIC_FQDN}" \
    KC_HOSTNAME_ADMIN="${PUBLIC_FQDN}"

  kubectl -n keycloak rollout status deployment/keycloak --timeout=300s

  sync_keycloak_cs_bridge_redirect_uri
fi

log "Building and loading bridge image (optional if image already in cluster)"
if command -v docker >/dev/null 2>&1; then
  docker build -t cs-bridge:latest "${ROOT}/bridge/app/"
  if [[ -n "${CLUSTER_NAME}" ]] && command -v kind >/dev/null 2>&1; then
    # kind load only affects the named cluster; kubectl apply uses current context — mismatch → ImagePullBackOff on docker.io/library/cs-bridge:latest
    if [[ "${SKIP_KIND_CLUSTER_CHECK:-}" != "1" ]] && command -v kubectl >/dev/null 2>&1; then
      kctx="$(kubectl config current-context 2>/dev/null || true)"
      if [[ "${kctx}" == kind-* ]]; then
        kcluster="${kctx#kind-}"
        if [[ "${kcluster}" != "${CLUSTER_NAME}" ]]; then
          log "ERROR: kubectl context is ${kctx} but CLUSTER_NAME=${CLUSTER_NAME}."
          log "       kind load only loads onto kind cluster \"${CLUSTER_NAME}\"; pods schedule on \"${kcluster}\" and then pull cs-bridge:latest from Docker Hub (fails)."
          log "       Fix: kubectl config use-context kind-${CLUSTER_NAME} and re-run, or export CLUSTER_NAME=${kcluster} and re-run."
          log "       Override (if intentional): SKIP_KIND_CLUSTER_CHECK=1"
          exit 1
        fi
      fi
    fi
    kind load docker-image cs-bridge:latest --name "${CLUSTER_NAME}"
  else
    log "Skipping kind load (set CLUSTER_NAME=your-kind-name to load)"
  fi
fi

log "Applying Flask bridge manifest"
kubectl apply -f "${OVERLAY}/bridge.yaml"

KC_BROWSER="${KEYCLOAK_BROWSER_BASE_URL:-${PUBLIC_BASE}/keycloak}"
KC_INTERNAL="${KEYCLOAK_INTERNAL_BASE_URL:-http://keycloak.keycloak.svc.cluster.local}"
KC_LEGACY="${KEYCLOAK_BASE_URL:-${KC_INTERNAL}}"

# When the bridge calls Keycloak over HTTPS (starbuck → apollo public ingress with
# self-signed certs), disable TLS verification — same philosophy as NO_SSL_VALIDATION=true
# in Helm.  Apollo's KC_INTERNAL is http://keycloak.keycloak.svc.cluster.local, so this
# is only set on the follower where KC_INTERNAL resolves to an https:// URL.
KC_TLS_VERIFY="true"
if [[ "${KC_INTERNAL}" == https://* ]]; then
  KC_TLS_VERIFY="false"
  log "KEYCLOAK_TLS_VERIFY=false (KC_INTERNAL=${KC_INTERNAL} is https:// with self-signed cert — matches NO_SSL_VALIDATION=true)"
fi

log "Patching bridge URLs (Hydra Admin must match Helm release name)"
log "  KEYCLOAK_BROWSER_BASE_URL=${KC_BROWSER}"
log "  KEYCLOAK_INTERNAL_BASE_URL=${KC_INTERNAL}"
log "  KEYCLOAK_TLS_VERIFY=${KC_TLS_VERIFY}"
# Keycloak token `iss` follows KC_HOSTNAME (host root), not the /keycloak Istio path prefix.
KC_ISSUER="${KEYCLOAK_ISSUER:-}"
if [[ -z "${KC_ISSUER}" ]]; then
  kbb="${KC_BROWSER%/}"
  if [[ "${kbb}" == */keycloak ]]; then
    KC_ISSUER="${kbb%/keycloak}/realms/data-exchange"
  else
    KC_ISSUER="${kbb}/realms/data-exchange"
  fi
fi
kubectl -n default set env deployment/flask-bridge \
  HYDRA_ADMIN_URL="http://${RELEASE_NAME}-thymus-hydra-admin:4445" \
  KEYCLOAK_BROWSER_BASE_URL="${KC_BROWSER}" \
  KEYCLOAK_INTERNAL_BASE_URL="${KC_INTERNAL}" \
  KEYCLOAK_BASE_URL="${KC_LEGACY}" \
  KEYCLOAK_TLS_VERIFY="${KC_TLS_VERIFY}" \
  KEYCLOAK_ISSUER="${KC_ISSUER}" \
  BRIDGE_CALLBACK_URL="${PUBLIC_BASE}/iam/bridge/login/callback"

kubectl rollout status deployment/flask-bridge -n default --timeout=180s

log "Applying VirtualService for /iam/bridge + Keycloak paths"
kubectl apply -f "${OVERLAY}/virtualservice-bridge-keycloak.yaml"

log "AuthorizationPolicy: allow anonymous ingress paths (Keycloak + Ephemeral + inter-VCP M2M)"
if command -v jq >/dev/null 2>&1; then
  if kubectl get authorizationpolicy jwt-authn-policy -n istio-system >/dev/null 2>&1; then
    kubectl get authorizationpolicy jwt-authn-policy -n istio-system -o json \
      | jq '.spec.rules[2].to[0].operation.paths += [
              "/protobuf*", "/keycloak*", "/realms/*", "/resources/*",
              "/castor/inter-vcp/*", "/amphora/inter-vcp/*"
            ]
          | .spec.rules[2].to[0].operation.paths |= unique' \
      | kubectl apply -f - \
      || log "WARN: jwt-authn-policy patch failed (rule index changed? helm upgrade cs-istio instead)"
  fi
else
  log "WARN: jq not found; patch jwt-authn-policy paths manually or helm upgrade cs-istio"
fi

# TLS_ENABLED=false inter-VCP VirtualService fixes.
#
# In HTTP-only mode cs-service-gateway-mtls is never created by Helm, so inter-VCP traffic from
# the partner VCP falls through to the public knative-ingress-gateway. The upstream chart
# fault-injects /castor/inter-vcp and /amphora/inter-vcp on that gateway (those paths are
# intentionally inaccessible from the public internet; the TLS gateway handles them instead).
# Without the fix:
#   castor:  POST /castor/inter-vcp/reservation → 403 (RBAC) then 404 (fault inject)
#   amphora: POST /amphora/inter-vcp/open       → 403 (RBAC) then 404 (fault + missing rewrite)
# Both break amphora create-secret / secret upload with "Sharing reservation failed" /
# "Failed to open values for operation".
log "Inter-VCP VirtualService fixes for TLS_ENABLED=false (idempotent)"
if command -v jq >/dev/null 2>&1; then
  # Castor: prepend a clean /castor/inter-vcp route (with /inter-vcp rewrite) before the
  # fault-inject catch-all. Idempotent: skip if the first route is already the clean one.
  if kubectl get vs castor -n default >/dev/null 2>&1; then
    kubectl get vs castor -n default -o json \
      | jq 'if (.spec.http[0].match[0].uri.prefix // "") == "/castor/inter-vcp"
               and (.spec.http[0].fault == null)
            then .
            else .spec.http = [{
              "match":   [{"uri":{"prefix":"/castor/inter-vcp"}}],
              "rewrite": {"uri":"/inter-vcp"},
              "route":   [{"destination":{"host":"cs-castor","port":{"number":10100}}}]
            }] + .spec.http
            end' \
      | kubectl apply -f - \
      || log "WARN: castor inter-VCP VS fix failed"
  fi

  # Amphora: on the existing amphora-inter-vcp-route remove the fault injection and add the
  # /inter-vcp URI rewrite (mirrors what amphora-inter-vcp VS does on cs-service-gateway-mtls).
  if kubectl get vs amphora -n default >/dev/null 2>&1; then
    kubectl get vs amphora -n default -o json \
      | jq '.spec.http = [.spec.http[] |
              if .name == "amphora-inter-vcp-route"
              then del(.fault) | . + {"rewrite":{"uri":"/inter-vcp"}}
              else .
              end]' \
      | kubectl apply -f - \
      || log "WARN: amphora inter-VCP VS fix failed"
  fi
else
  log "WARN: jq not found; skipping inter-VCP VS fixes — see README 'Inter-VCP service paths 403/404'"
fi

# cs-etcd-gateway-mtls: Helm only renders this Gateway when TLS_ENABLED=true. Without it the
# follower's klyshko-controller-manager cannot watch the leader's etcd over TCP:2379, so
# /klyshko/heads/1 is never written and no TupleGenerationTasks are created on the follower
# (no tuples → every create-secret fails). Apply on the leader only (where cs-etcd-0 runs).
if kubectl get pod cs-etcd-0 -n default >/dev/null 2>&1; then
  if ! kubectl get gateway cs-etcd-gateway-mtls -n default >/dev/null 2>&1; then
    log "Applying cs-etcd-gateway-mtls (Klyshko etcd TCP listener — TLS_ENABLED=false workaround)"
    kubectl apply -f - <<'EOF'
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: cs-etcd-gateway-mtls
  namespace: default
spec:
  selector:
    istio: ingressgateway
  servers:
    - port:
        number: 2379
        name: etcd-tcp
        protocol: TCP
      hosts:
        - "*"
EOF
  fi
fi

# Istio / Knative quirks for HTTP labs (kind + MetalLB + default Knative Gateway):
# - Knative's Gateway often declares HTTPS:443 only; Thymus VS expects plain HTTP when PUBLIC_SCHEME=http.
# - ingressgateway Service http2 → targetPort must match whichever Envoy listener actually carries
#   Gateway routes (/iam/oauth/…). Helm often maps 8080 → 8080; older notes assumed 8080 refused and 8081
#   was correct — on many installs routes live only on 8080, so blind 8081 breaks with HTTP 404.
# - VirtualService "thymus" ends with prefix /iam/ → catches /iam/bridge/* before the bridge-only VS.
log "Istio ingress tweaks for HTTP + bridge routing (idempotent)"
if [[ "${PUBLIC_SCHEME}" == "http" ]]; then
  # KnativeServing declares gateway listeners (often HTTPS:443 only). Patching the Gateway alone
  # is not durable — the operator reapplies spec without HTTP:80 → VS routes never attach to the
  # HTTP listener → curl gets 404 (NR). Persist HTTP on KnativeServing when possible.
  if kubectl get knativeserving knative-serving -n knative-serving >/dev/null 2>&1; then
    if ! kubectl get knativeserving knative-serving -n knative-serving -o jsonpath='{.spec.ingress.istio.knative-ingress-gateway.servers[*].port.number}' 2>/dev/null | tr ' ' '\n' | grep -qx '80'; then
      log "Patching KnativeServing: add HTTP:80 to knative-ingress-gateway (persistent)"
      kubectl patch knativeserving knative-serving -n knative-serving --type=json \
        -p='[{"op":"add","path":"/spec/ingress/istio/knative-ingress-gateway/servers/-","value":{"hosts":["*"],"port":{"number":80,"name":"http","protocol":"HTTP"}}}]' \
        || log "WARN: could not patch KnativeServing (gateway HTTP may be stripped by operator)"
    fi
  fi
  if ! kubectl get gateway knative-ingress-gateway -n knative-serving -o jsonpath='{.spec.servers[*].port.number}' 2>/dev/null | tr ' ' '\n' | grep -qx '80'; then
    kubectl patch gateway knative-ingress-gateway -n knative-serving --type=json \
      -p='[{"op":"add","path":"/spec/servers/-","value":{"hosts":["*"],"port":{"number":80,"name":"http","protocol":"HTTP"}}}]' \
      || log "WARN: could not add HTTP:80 to knative-ingress-gateway (operator may reconcile)"
  fi
  if command -v jq >/dev/null 2>&1; then
    http_idx="$(kubectl get svc istio-ingressgateway -n istio-system -o json | jq -r '.spec.ports | map(.name) | index("http2")')"
    if [[ -n "${http_idx}" && "${http_idx}" != "null" ]] \
      && kubectl get deploy istio-ingressgateway -n istio-system >/dev/null 2>&1; then
      cur_tgt="$(kubectl get svc istio-ingressgateway -n istio-system -o json | jq -r ".spec.ports[${http_idx}].targetPort")"
      # Probe from inside Envoy: RDS for /iam/oauth may bind to listener 8080 or 8081 depending on Istio /
      # Knative netting — pick whichever returns Hydra alive, otherwise leave the Service unchanged.
      probe_oauth_listener() {
        local port="$1"
        kubectl exec -n istio-system deploy/istio-ingressgateway -c istio-proxy -- \
          curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 6 \
          -H "Host: ${PUBLIC_FQDN}" \
          "http://127.0.0.1:${port}/iam/oauth/health/alive" 2>/dev/null || printf '%s' '000'
      }
      c8080="$(probe_oauth_listener 8080)"
      c8081="$(probe_oauth_listener 8081)"
      desired=""
      if [[ "${c8080}" == "200" && "${c8081}" != "200" ]]; then desired=8080
      elif [[ "${c8081}" == "200" && "${c8080}" != "200" ]]; then desired=8081
      elif [[ "${c8080}" == "200" && "${c8081}" == "200" ]]; then
        desired="${cur_tgt}"
      fi
      if [[ -n "${desired}" && "${desired}" =~ ^808[01]$ ]] && [[ "${cur_tgt}" != "${desired}" ]]; then
        log "Patching istio-ingressgateway http2 targetPort ${cur_tgt} → ${desired} (probes 8080=${c8080} 8081=${c8081})"
        kubectl patch svc istio-ingressgateway -n istio-system --type=json \
          -p="[{\"op\":\"replace\",\"path\":\"/spec/ports/${http_idx}/targetPort\",\"value\":${desired}}]"
      elif [[ "${c8080}" != "200" && "${c8081}" != "200" ]]; then
        log "WARN: Neither listener 8080 nor 8081 returned 200 on /iam/oauth/health/alive (${c8080}/${c8081}); skip targetPort tweak — check VirtualService/Gateway/Hydra"
      fi
    fi
  else
    log "WARN: jq not found; skipping istio-ingressgateway http2 targetPort alignment (install jq)"
  fi
fi

if command -v jq >/dev/null 2>&1; then
  if ! kubectl get virtualservice thymus -n default -o jsonpath='{.spec.http[*].name}' 2>/dev/null | grep -q 'Flask bridge route'; then
    insert_at="$(kubectl get virtualservice thymus -n default -o json | jq -r '(.spec.http | length) - 1')"
    kubectl patch virtualservice thymus -n default --type=json \
      -p="[{\"op\":\"add\",\"path\":\"/spec/http/${insert_at}\",\"value\":{\"match\":[{\"uri\":{\"prefix\":\"/iam/bridge/\"}}],\"name\":\"Flask bridge route\",\"route\":[{\"destination\":{\"host\":\"flask-bridge-svc.default.svc.cluster.local\",\"port\":{\"number\":5000}}}]}}]" \
      || log "WARN: could not insert Flask bridge route into VirtualService thymus (chart layout changed?)"
  fi
else
  log "WARN: jq not found; skipping VirtualService thymus bridge route insert (install jq)"
fi

log "Applying OAuth2Client override (Hydra maester)"
kubectl apply -f "${OVERLAY}/oauth2client.yaml"

log "Done. Next:"
if [[ "${SKIP_KEYCLOAK:-}" == "1" ]]; then
  echo "  (SKIP_KEYCLOAK) Ensure Keycloak client cs-bridge includes redirect URI: ${PUBLIC_BASE}/iam/bridge/login/callback"
fi
echo "  1) Confirm Gateway name: kubectl get gateway -A"
echo "     If bridge VS does not receive traffic, edit gateways: in ${OVERLAY}/virtualservice-bridge-keycloak.yaml"
echo "  2) cs CLI config: oauth endpoints under ${PUBLIC_BASE}/iam/oauth/"
echo "  3) Update ~/.cs/config oauth2ClientId after each Thymus/Hydra reinstall:"
echo "       ${ROOT}/scripts/print-thymus-oauth-client-id.sh"
echo "  4) kind / MetalLB: if curl to ${PUBLIC_BASE} fails with connection refused, reach ingress via node IP + NodePort:"
echo "       http_port=\$(kubectl get svc istio-ingressgateway -n istio-system -o jsonpath='{.spec.ports[?(@.name==\"http2\")].nodePort}')"
echo "       node_ip=\$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type==\"InternalIP\")].address}')"
echo "       curl -sS \"http://\${node_ip}:\${http_port}/iam/oauth/health/alive\""
