#!/usr/bin/env bash
# Remove PoC workloads: manual Keycloak/bridge overlay, then all Helmfile releases.
#
# Usage (from repo root or this directory):
#   export RELEASE_NAME=cs PLAYER_ID=0 PARTNER_COUNT=2
#   export PARTNER_FQDN_0=YOUR.sslip.io PARTNER_FQDN_1=YOUR.sslip.io   # same host OK for single-cluster lab
#   ./scripts/teardown-stack.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
POC_ROOT="$(cd "${ROOT}/.." && pwd)"

log() { echo -e "\033[1;33m[teardown] $*\033[0m"; }

log "Deleting manual overlay (VirtualService, bridge, OAuth2Client, Keycloak)"
kubectl delete -f "${ROOT}/manual/virtualservice-bridge-keycloak.yaml" --ignore-not-found
kubectl delete -f "${POC_ROOT}/03-bridge/manifests/bridge.yaml" --ignore-not-found
kubectl delete -f "${POC_ROOT}/01-thymus/oauth2client.yaml" --ignore-not-found
kubectl delete -f "${POC_ROOT}/02-keycloak/keycloak.yaml" --ignore-not-found || true
kubectl delete namespace keycloak --ignore-not-found --wait=true

cd "${ROOT}"
log "helmfile destroy (same env vars as sync)"
helmfile destroy --skip-deps "$@"

log "Done. Cluster-wide CRDs/operators may remain (e.g. Zalando postgres operator)."
log "Redeploy: set PROTOCOL, TLS_ENABLED, CS_INGRESS_GATEWAY as needed, then:"
log "  helmfile sync"
log "  PUBLIC_FQDN=... PUBLIC_SCHEME=... ./scripts/apply-manual-bridge-keycloak.sh"
