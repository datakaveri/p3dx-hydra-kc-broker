#!/usr/bin/env bash
# Copy a minimal, end-to-end TLS deploy bundle to another repo/checkout.
#
# Preserves layout expected by helmfile + apply-manual-bridge-keycloak.sh:
#   DEST/poc/cs-as-is-plus-bridge/
#   DEST/poc/{01-thymus,02-keycloak,03-bridge}/
#   DEST/carbynestack/deployments/{helmfile.d,charts}/
#
# Usage:
#   ./scripts/copy-e2e-bundle.sh
#   ./scripts/copy-e2e-bundle.sh ~/workspace/p3dx-hydra-kc-broker
#
set -euo pipefail

SRC_REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
DEST="${1:-${HOME}/workspace/p3dx-hydra-kc-broker}"

log() { echo "[copy-e2e] $*"; }

if [[ ! -d "${SRC_REPO}/poc/cs-as-is-plus-bridge" ]]; then
  echo "Expected poc/cs-as-is-plus-bridge under ${SRC_REPO}" >&2
  exit 1
fi

mkdir -p "${DEST}"

copy() {
  local from="$1" to="$2"
  mkdir -p "$(dirname "${to}")"
  if [[ -e "${from}" ]]; then
    cp -a "${from}" "${to}"
    log "  ${to}"
  else
    echo "MISSING: ${from}" >&2
    exit 1
  fi
}

rsync_dir() {
  local from="$1" to="$2"
  shift 2
  mkdir -p "${to}"
  rsync -a "$@" "${from}/" "${to}/"
  log "  ${to}/"
}

log "Source: ${SRC_REPO}"
log "Dest:   ${DEST}"

# --- poc/cs-as-is-plus-bridge (no platform tarballs / generated certs) ---
BRIDGE_SRC="${SRC_REPO}/poc/cs-as-is-plus-bridge"
BRIDGE_DEST="${DEST}/poc/cs-as-is-plus-bridge"
mkdir -p "${BRIDGE_DEST}"

for f in \
  helmfile.yaml \
  0080.thymus.bridge.yaml \
  README-TLS.md \
  README.md; do
  copy "${BRIDGE_SRC}/${f}" "${BRIDGE_DEST}/${f}"
done

rsync_dir "${BRIDGE_SRC}/manual" "${BRIDGE_DEST}/manual"
rsync_dir "${BRIDGE_SRC}/scripts" "${BRIDGE_DEST}/scripts"
rsync_dir "${BRIDGE_SRC}/examples" "${BRIDGE_DEST}/examples"

# --- sibling poc overlays (scripts use POC_ROOT=poc/) ---
copy "${SRC_REPO}/poc/01-thymus/oauth2client.yaml" "${DEST}/poc/01-thymus/oauth2client.yaml"
copy "${SRC_REPO}/poc/02-keycloak/keycloak.yaml" "${DEST}/poc/02-keycloak/keycloak.yaml"
rsync_dir "${SRC_REPO}/poc/03-bridge" "${DEST}/poc/03-bridge"

# --- carbynestack helmfile fragments + local charts (helmfile ../../carbynestack/...) ---
rsync_dir "${SRC_REPO}/carbynestack/deployments/helmfile.d" "${DEST}/carbynestack/deployments/helmfile.d"
rsync_dir "${SRC_REPO}/carbynestack/deployments/charts" "${DEST}/carbynestack/deployments/charts"

chmod +x "${BRIDGE_DEST}/scripts/"*.sh 2>/dev/null || true

log "Done. Deploy from: ${BRIDGE_DEST}"
log "  cd ${BRIDGE_DEST} && less README-TLS.md"
