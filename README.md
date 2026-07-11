# Carbyne Stack + Keycloak bridge — TLS deployment

Deploy a two-cluster Carbyne Stack Virtual Cloud (`kind-apollo` + `kind-starbuck`) over HTTPS, with Hydra delegating login, consent, and logout to a small **Go bridge** service backed by an **external Keycloak** instance instead of the default Kratos UI.

## What this deploys

- Carbyne Stack Helmfile releases from `carbynestack/deployments/helmfile.d/`, with **Thymus** forked in `helmfile.d/0080.thymus.bridge.yaml` (Hydra → bridge; Kratos UI off)
- The **bridge**, its Hydra `OAuth2Client` override, and its Istio route as a normal Helmfile release: `helmfile.d/0085.bridge.yaml` (chart: `carbynestack/deployments/charts/bridge`) — deployed by the same `helmfile sync` as everything else

Keycloak is **not** deployed by this repo — bring your own instance (e.g. running locally) and point the bridge at it via the `KEYCLOAK_*` env vars below.

The bridge container image is not published anywhere — build and `kind load` it yourself with `scripts/build-load-bridge-image.sh` **before** `helmfile sync` (the Deployment uses `imagePullPolicy: IfNotPresent`, so the image must already be in the cluster). One thing stays outside Helm entirely, since it isn't a Kubernetes resource: syncing your redirect URI onto the external Keycloak's `cs-bridge` client, via `scripts/apply-manual-bridge-keycloak.sh`, run after `helmfile sync`.

Everything else (platform setup, TLS certs, Istio/Knative config) is exactly the upstream [Carbyne Stack manual deployment guide](https://carbynestack.io/documentation/getting-started/deployment/manual/stack/) — this repo intentionally doesn't fork or patch any of it.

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

## Step 1 — Build the bridge image, then `helmfile sync`

Keycloak is external — you run it yourself (e.g. locally) with realm `data-exchange` and
a `cs-bridge` client already created. Both clusters point at the **same** Keycloak
instance; you supply the URLs at which it's actually reachable from each context
(browser, in-cluster pod, and the shell you run scripts from are three different vantage
points — "localhost" is not the same address in all three unless you're doing everything
on one machine).

`KEYCLOAK_BROWSER_BASE_URL` / `KEYCLOAK_INTERNAL_BASE_URL` / `BRIDGE_CLIENT_SECRET` are
required by the bridge chart at `helmfile sync` time; set them once, they're the same for
both clusters:

```bash
export KEYCLOAK_BROWSER_BASE_URL="http://localhost:8080"   # reachable from your browser
export KEYCLOAK_INTERNAL_BASE_URL="http://172.18.0.1:8080" # reachable from cluster pods
export BRIDGE_CLIENT_SECRET="<cs-bridge client secret>"
```

**If Keycloak runs locally as a Docker container** (e.g. `docker run ... quay.io/keycloak/keycloak`,
not inside the kind clusters), `localhost` does **not** work for `KEYCLOAK_INTERNAL_BASE_URL` —
inside a pod, `localhost` is the pod itself. Use the `kind` Docker network's own gateway
IP instead, which both apollo's and starbuck's kind nodes can reach (same host, same
Docker network) and which routes to any port your Keycloak container published:

```bash
docker network inspect kind --format '{{(index .IPAM.Config 0).Gateway}}'   # e.g. 172.18.0.1
```

**If Keycloak is remote** (a real hostname — internal DNS, VPN, public internet), this
whole problem disappears: a real hostname resolves the same from your browser, from pods,
and from your shell, so all three `KEYCLOAK_*_BASE_URL` variables (see Step 2 for
`KEYCLOAK_ADMIN_BASE_URL`) are typically just the same URL, e.g.
`https://keycloak.example.org`. Add `KEYCLOAK_TLS_VERIFY=false` (bridge) /
`KEYCLOAK_ADMIN_INSECURE=1` (sync script) if it's on a self-signed or internal CA cert.

Deploy **follower first**, then **leader** (same order as upstream Carbyne Stack).

```bash
# Starbuck (follower) — Ephemeral discovery must reach the leader over HTTPS
kubectl config use-context kind-starbuck
export PLAYER_ID=1 DISCOVERY_MASTER_PORT=443 TLS_SECRET_NAME=starbuck-tls-secret-generic CLUSTER_NAME=starbuck
./scripts/build-load-bridge-image.sh && helmfile sync

# Apollo (leader)
kubectl config use-context kind-apollo
export PLAYER_ID=0 TLS_SECRET_NAME=apollo-tls-secret-generic CLUSTER_NAME=apollo
unset DISCOVERY_MASTER_PORT
./scripts/build-load-bridge-image.sh && helmfile sync
```

Wait until pods are ready on both clusters.

**Teardown / reinstall:** `./scripts/teardown-stack.sh`, then repeat from Step 1.

After **every** `helmfile sync`, repeat **Steps 2–4**.

---

## Step 2 — Sync Keycloak redirect URI

Registers a cluster's bridge callback URL on the external Keycloak's `cs-bridge` client —
a Keycloak Admin API call, not a Kubernetes resource, so Helm can't manage it. Doesn't
touch `kubectl` at all; run once per cluster, in either order (redirect URIs merge
additively):

```bash
export KEYCLOAK_ADMIN_BASE_URL="http://localhost:8080"   # reachable from this shell
export KEYCLOAK_ADMIN_PASSWORD="<your Keycloak admin password>"

PUBLIC_SCHEME=https PUBLIC_FQDN="${APOLLO_FQDN}"   ./scripts/apply-manual-bridge-keycloak.sh
PUBLIC_SCHEME=https PUBLIC_FQDN="${STARBUCK_FQDN}" ./scripts/apply-manual-bridge-keycloak.sh
```

If needed, add a callback URL manually in Keycloak Admin → realm `data-exchange` → Clients → `cs-bridge`.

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

For each provider (apollo, starbuck), set:

- `thymusServiceUrl`: `https://<PROVIDER_FQDN>/iam/oauth`
- `oauth2ClientId`: from `print-thymus-oauth-client-id.sh` above
- All other CS service URLs (`amphoraServiceUrl`, `castorServiceUrl`, `ephemeralServiceUrl`) as `https://<PROVIDER_FQDN>/...` per the standard Carbyne Stack CLI config layout
- `noSslValidation: true` for self-signed certs

Details: https://carbynestack.io/documentation/getting-started/cli/

### Login

```bash
java -jar cs.jar login
```
