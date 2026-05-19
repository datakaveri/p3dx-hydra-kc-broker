# Bridge + Keycloak overlay manifests

Raw Kubernetes resources applied **after** `helmfile sync` by `scripts/apply-manual-bridge-keycloak.sh` from the repository root.

| File | Purpose |
|------|---------|
| `keycloak.yaml` | Keycloak deployment (apollo only; starbuck uses `SKIP_KEYCLOAK=1`) |
| `bridge.yaml` | Flask bridge deployment |
| `virtualservice-bridge-keycloak.yaml` | Istio routes for `/iam/bridge/*` and `/keycloak` |
| `oauth2client.yaml` | Hydra OAuth2Client override (Maester) |

Bridge container image is built from `bridge/app/` at the repository root.
