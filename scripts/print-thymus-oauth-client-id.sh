#!/usr/bin/env bash
# Print Hydra public-client id(s) from Kubernetes (one per VCP / cluster).
#
# Maester stores the id in Secret thymus-client-secret; it changes when Hydra's
# DB is recreated or the client is re-provisioned — refresh ~/.cs oauth2ClientId
# after helmfile sync / reinstall (see README "invalid_client").
#
# Usage:
#   ./scripts/print-thymus-oauth-client-id.sh
#   ./scripts/print-thymus-oauth-client-id.sh kind-apollo kind-starbuck
set -euo pipefail

if [[ "$#" -eq 0 ]]; then
  mapfile -t kindctxs < <(kubectl config get-contexts -o name 2>/dev/null | grep -E '^kind-' || true)
  if [[ "${#kindctxs[@]}" -gt 0 ]]; then
    CTXS=("${kindctxs[@]}")
  else
    cur="$(kubectl config current-context 2>/dev/null || true)"
    if [[ -z "${cur}" ]]; then
      echo "No kubectl context; pass context name(s) explicitly."
      exit 1
    fi
    CTXS=("${cur}")
  fi
else
  CTXS=("$@")
fi

for ctx in "${CTXS[@]}"; do
  if [[ -z "${ctx}" ]]; then
    continue
  fi
  if ! kubectl config get-contexts "${ctx}" >/dev/null 2>&1; then
    echo "${ctx}	(skipped: no such context)"
    continue
  fi
  cid="$(kubectl --context "${ctx}" get secret thymus-client-secret -n default -o jsonpath='{.data.CLIENT_ID}' 2>/dev/null | base64 -d || true)"
  if [[ -z "${cid}" ]]; then
    echo "${ctx}	ERROR: no Secret thymus-client-secret in namespace default"
    continue
  fi
  printf '%s\toauth2ClientId=%s\n' "${ctx}" "${cid}"
done
