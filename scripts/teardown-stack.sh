#!/usr/bin/env bash
# Remove all Helmfile releases, including the bridge (Keycloak itself is external and
# not managed here).
#
# Usage (from repo root or this directory):
#   export RELEASE_NAME=cs PLAYER_ID=0 PARTNER_COUNT=2
#   export PARTNER_FQDN_0=YOUR.sslip.io PARTNER_FQDN_1=YOUR.sslip.io   # same host OK for single-cluster lab
#   ./scripts/teardown-stack.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

log() { echo -e "\033[1;33m[teardown] $*\033[0m"; }

cd "${ROOT}"
log "helmfile destroy (same env vars as sync)"
helmfile destroy --skip-deps "$@"

log "Done. Cluster-wide CRDs/operators may remain (e.g. Zalando postgres operator)."
log "Redeploy: set PROTOCOL, TLS_ENABLED, CS_INGRESS_GATEWAY, KEYCLOAK_* as needed, then:"
log "  ./scripts/build-load-bridge-image.sh"
log "  helmfile sync"
log "  PUBLIC_FQDN=... PUBLIC_SCHEME=... ./scripts/apply-manual-bridge-keycloak.sh"
