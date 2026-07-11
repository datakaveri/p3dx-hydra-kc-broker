#!/usr/bin/env bash
# Build the bridge image and load it into a kind cluster. Run this BEFORE
# `helmfile sync` — the bridge Deployment (helmfile.d/0085.bridge.yaml) uses
# imagePullPolicy: IfNotPresent, so the image must already be in the cluster
# by the time helmfile creates the Deployment.
#
# Usage:
#   CLUSTER_NAME=apollo ./scripts/build-load-bridge-image.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLUSTER_NAME="${CLUSTER_NAME:-}"

log() { echo -e "\033[1;36m[bridge-image] $*\033[0m"; }

if ! command -v docker >/dev/null 2>&1; then
  log "docker not found; skipping build"
  exit 0
fi

docker build -t cs-bridge:latest "${ROOT}/bridge/app/"

if [[ -z "${CLUSTER_NAME}" ]] || ! command -v kind >/dev/null 2>&1; then
  log "Skipping kind load (set CLUSTER_NAME=your-kind-name to load)"
  exit 0
fi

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
