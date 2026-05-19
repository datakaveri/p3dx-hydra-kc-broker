# Carbyne Stack + Keycloak / Flask bridge — TLS deployment

Deploy a two-cluster Carbyne Stack Virtual Cloud (`kind-apollo` + `kind-starbuck`) over HTTPS, with Hydra delegating login, consent, and logout to a **Flask bridge** backed by **Keycloak** instead of the default Kratos UI.

## What this deploys

- Carbyne Stack Helmfile releases from `carbynestack/deployments/helmfile.d/`, with **Thymus** forked in `helmfile.d/0080.thymus.bridge.yaml` (Hydra → bridge; Kratos UI off)
- **Keycloak**, **bridge**, and extra Istio routes from `carbynestack/deployments/overlay/`, applied after each `helmfile sync` via `scripts/apply-manual-bridge-keycloak.sh`

## Prerequisites

- Helmfile, Helm 3, kubectl
- Two Kubernetes clusters with the platform stack from [Carbyne Stack platform setup](https://carbynestack.io/documentation/getting-started/deployment/manual/platform-setup/)
- Complete the shared setup from [Virtual Cloud Deployment](https://carbynestack.io/documentation/getting-started/deployment/manual/stack/#virtual-cloud-deployment) **through the Knative ingress TLS patch** (export `APOLLO_*` / `STARBUCK_*` / `PARTNER_*` variables, create TLS secrets on both clusters, patch `knative-ingress-gateway`). Use `PROTOCOL=https`, `TLS_ENABLED=true`, and `NO_SSL_VALIDATION=true`.

All commands below run from the **repository root**:

```bash
cd <repo-root>
```

On each cluster, `PARTNER_FQDN_${PLAYER_ID}` and the bridge `PUBLIC_FQDN` must use the same **sslip.io** hostname.

---

## Step 1 — `helmfile sync`

Deploy **follower first**, then **leader** (same order as upstream Carbyne Stack).

**Starbuck (follower)** — Ephemeral discovery must reach the leader over HTTPS:

```bash
kubectl config use-context kind-starbuck
export PLAYER_ID=1
export DISCOVERY_MASTER_PORT=443
export TLS_SECRET_NAME=starbuck-tls-secret-generic

helmfile deps   # if needed
helmfile sync
```

**Apollo (leader):**

```bash
kubectl config use-context kind-apollo
export PLAYER_ID=0
export TLS_SECRET_NAME=apollo-tls-secret-generic
unset DISCOVERY_MASTER_PORT

helmfile sync
```

Wait until pods are ready on both clusters.

**Teardown / reinstall:** `./scripts/teardown-stack.sh`, then repeat from Step 1.

After **every** `helmfile sync`, repeat **Steps 2–4**.

---

## Step 2 — Keycloak + bridge overlay

One Keycloak instance on **apollo**. Starbuck runs the bridge only. A third pass on apollo registers both redirect URIs on the `cs-bridge` client.

| Variable | Apollo (1) | Starbuck (2) | Apollo (3) |
|----------|------------|--------------|------------|
| `SKIP_KEYCLOAK` | unset | `1` | unset |
| `SYNC_KEYCLOAK_REDIRECTS_ONLY` | — | — | `1` |
| `PUBLIC_SCHEME` | `https` | `https` | `https` |
| `PUBLIC_FQDN` | `$APOLLO_FQDN` | `$STARBUCK_FQDN` | `$APOLLO_FQDN` |
| `KEYCLOAK_*_BASE_URL` | default | apollo URLs | — |
| `KEYCLOAK_EXTRA_REDIRECT_URIS` | — | — | starbuck callback |

### 2.1 Apollo — Keycloak + bridge

```bash
kubectl config use-context kind-apollo
unset SKIP_KEYCLOAK

export PUBLIC_SCHEME=https
export PUBLIC_FQDN="${APOLLO_FQDN}"
export CLUSTER_NAME=apollo
export RELEASE_NAME=cs

./scripts/apply-manual-bridge-keycloak.sh
```

### 2.2 Starbuck — bridge only

```bash
kubectl config use-context kind-starbuck
export SKIP_KEYCLOAK=1

export PUBLIC_SCHEME=https
export PUBLIC_FQDN="${STARBUCK_FQDN}"
export CLUSTER_NAME=starbuck
export RELEASE_NAME=cs
export KEYCLOAK_BROWSER_BASE_URL="https://${APOLLO_FQDN}/keycloak"
export KEYCLOAK_INTERNAL_BASE_URL="https://${APOLLO_FQDN}/keycloak"

./scripts/apply-manual-bridge-keycloak.sh
```

### 2.3 Apollo — both redirect URIs

```bash
kubectl config use-context kind-apollo

export PUBLIC_SCHEME=https
export PUBLIC_FQDN="${APOLLO_FQDN}"
export KEYCLOAK_EXTRA_REDIRECT_URIS="https://${STARBUCK_FQDN}/iam/bridge/login/callback"
SYNC_KEYCLOAK_REDIRECTS_ONLY=1 ./scripts/apply-manual-bridge-keycloak.sh
```

If needed, add `https://${STARBUCK_FQDN}/iam/bridge/login/callback` in Keycloak Admin → realm `data-exchange` → Clients → `cs-bridge`.

---

## Step 3 — Verify

Self-signed certs: use `curl -k`.

```bash
export BASE="https://${APOLLO_FQDN}"   # or STARBUCK_FQDN on starbuck

curl -skS "${BASE}/iam/oauth/health/alive"    # {"status":"ok"}
curl -skS "${BASE}/iam/bridge/health"

CLIENT_ID="$(kubectl get secret thymus-client-secret -n default \
  -o jsonpath='{.data.CLIENT_ID}' | base64 -d)"
echo "${BASE}/iam/oauth/oauth2/auth?client_id=${CLIENT_ID}&..."
```

Do not run `cs.jar login` until both curls succeed.

---

## Step 4 — CS CLI

### OAuth client IDs

After every `helmfile sync` or DB reset:

```bash
./scripts/print-thymus-oauth-client-id.sh kind-apollo kind-starbuck
```

Each cluster has its own UUID; map them to the matching provider in `~/.cs/config`.

### `~/.cs/config`

Use [`examples/cs-config.https.two-vcp.template.json`](examples/cs-config.https.two-vcp.template.json):

- All URLs `https://` with the correct `*.sslip.io` host per provider
- `noSslValidation: true` for self-signed certs
- See [`examples/README.md`](examples/README.md) if your `cs.jar` rejects `thymusServiceUrl`

Details: https://carbynestack.io/documentation/getting-started/cli/

### Login

```bash
java -jar cs.jar login
```
