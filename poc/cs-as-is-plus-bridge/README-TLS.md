# Carbyne Stack (upstream Helmfile) + Keycloak / Flask bridge — TLS deployment

Step-by-step guide for the **HTTPS / two-cluster** flow (`kind-apollo` + `kind-starbuck`).

For the full POC reference (HTTP options, troubleshooting, edge cases), see [`README.md`](README.md).

---

## What this deploys

- Standard Carbyne Stack Helmfile from [`carbynestack/deployments/helmfile.d/`](../../carbynestack/deployments/helmfile.d/)
- **Thymus** replaced by [`0080.thymus.bridge.yaml`](0080.thymus.bridge.yaml) — Hydra delegates login/consent/logout to the **Flask bridge** (Kratos UI off)
- **Keycloak**, **bridge**, and extra Istio routes applied **after** each `helmfile sync` via [`scripts/apply-manual-bridge-keycloak.sh`](scripts/apply-manual-bridge-keycloak.sh)

---

## Repository layout

| Path | Role |
|------|------|
| [`helmfile.yaml`](helmfile.yaml) | Upstream releases + local Thymus fork |
| [`0080.thymus.bridge.yaml`](0080.thymus.bridge.yaml) | Hydra → bridge; Kratos/UI scaled off |
| [`manual/virtualservice-bridge-keycloak.yaml`](manual/virtualservice-bridge-keycloak.yaml) | Istio routes for `/iam/bridge/*` and Keycloak |
| [`scripts/apply-manual-bridge-keycloak.sh`](scripts/apply-manual-bridge-keycloak.sh) | Post-sync Keycloak + bridge + routing |
| [`scripts/print-thymus-oauth-client-id.sh`](scripts/print-thymus-oauth-client-id.sh) | OAuth client UUID per cluster |
| [`scripts/teardown-stack.sh`](scripts/teardown-stack.sh) | Remove overlay + Helm releases |

External manifests: Keycloak [`poc/02-keycloak/`](../02-keycloak/), bridge [`poc/03-bridge/`](../03-bridge/), OAuth2Client [`poc/01-thymus/oauth2client.yaml`](../01-thymus/oauth2client.yaml).

---

## Prerequisites

- Helmfile, Helm 3, kubectl
- Two clusters with platform from https://carbynestack.io/documentation/getting-started/deployment/manual/platform-setup/ (**before** this Helmfile)
- `PARTNER_COUNT=2`

All commands run from:

```bash
cd poc/cs-as-is-plus-bridge
```

---

## Deployment overview

| Step | What | Where |
|------|------|--------|
| 1 | Export stack env vars + TLS secrets | Both clusters |
| 2 | Patch Knative ingress gateway for TLS | Both clusters |
| 3 | `helmfile sync` (follower, then leader) | `kind-starbuck` → `kind-apollo` |
| 4 | Bridge overlay (3 passes) | apollo → starbuck → apollo |
| 5 | Verify HTTPS curls | Each cluster ingress |
| 6 | Refresh `~/.cs/config` | Workstation |

After **every** `helmfile sync`, repeat **steps 4–6**.

---

## Step 1 — Environment and TLS

### 1.1 Ingress IPs and shared exports

```bash
kubectl config use-context kind-apollo
kubectl get svc istio-ingressgateway -n istio-system -o jsonpath='{.status.loadBalancer.ingress[0].ip}{"\n"}'

kubectl config use-context kind-starbuck
kubectl get svc istio-ingressgateway -n istio-system -o jsonpath='{.status.loadBalancer.ingress[0].ip}{"\n"}'
```

Set exports (adjust IPs to match MetalLB):

```bash
export APOLLO_IP="172.18.1.128"
export APOLLO_FQDN="${APOLLO_IP}.sslip.io"
export STARBUCK_IP="172.18.2.128"
export STARBUCK_FQDN="${STARBUCK_IP}.sslip.io"

export PARTNER_COUNT=2
export PARTNER_FQDN_0=$APOLLO_FQDN
export PARTNER_FQDN_1=$STARBUCK_FQDN
export ETCD_MASTER_URL=$APOLLO_FQDN
export ETCD_MASTER_IP=$APOLLO_IP
export RELEASE_NAME=cs
export PROTOCOL=https
export TLS_ENABLED=true
export NO_SSL_VALIDATION=true
export CS_INGRESS_GATEWAY=knative-serving/knative-ingress-gateway
```

On each cluster, `PARTNER_FQDN_${PLAYER_ID}` and bridge `PUBLIC_FQDN` must use the same **sslip.io** hostname.

### 1.2 TLS certificates and secrets

Same as [stack.md — Configure TLS](../../getting-started/deployment/manual/stack.md):

```bash
mkdir -p certs
openssl req -x509 -newkey rsa:4096 -keyout certs/apollo_key.pem -out certs/apollo_cert.pem -days 365 -nodes \
  -subj "/CN=${APOLLO_FQDN}" -addext "subjectAltName=DNS:${APOLLO_FQDN},IP:${APOLLO_IP}"
openssl req -x509 -newkey rsa:4096 -keyout certs/starbuck_key.pem -out certs/starbuck_cert.pem -days 365 -nodes \
  -subj "/CN=${STARBUCK_FQDN}" -addext "subjectAltName=DNS:${STARBUCK_FQDN},IP:${STARBUCK_IP}"

kubectl config use-context kind-apollo
kubectl create secret generic apollo-tls-secret-generic -n istio-system \
  --from-file=tls.key=certs/apollo_key.pem --from-file=tls.crt=certs/apollo_cert.pem --from-file=cacert=certs/starbuck_cert.pem
kubectl get secret apollo-tls-secret-generic -n istio-system -o yaml \
  | sed 's/namespace: istio-system/namespace: knative-serving/' | kubectl apply -n knative-serving -f -
kubectl get secret apollo-tls-secret-generic -n istio-system -o yaml \
  | sed 's/namespace: istio-system/namespace: default/' | kubectl apply -n default -f -

kubectl config use-context kind-starbuck
kubectl create secret generic starbuck-tls-secret-generic -n istio-system \
  --from-file=tls.key=certs/starbuck_key.pem --from-file=tls.crt=certs/starbuck_cert.pem --from-file=cacert=certs/apollo_cert.pem
kubectl get secret starbuck-tls-secret-generic -n istio-system -o yaml \
  | sed 's/namespace: istio-system/namespace: knative-serving/' | kubectl apply -n knative-serving -f -
kubectl get secret starbuck-tls-secret-generic -n istio-system -o yaml \
  | sed 's/namespace: istio-system/namespace: default/' | kubectl apply -n default -f -
```

### 1.3 Patch Knative gateway (SIMPLE TLS)

```bash
kubectl config use-context kind-apollo
kubectl patch gateway knative-ingress-gateway -n knative-serving --type=json \
  --patch='[{"op":"add","path":"/spec/servers/0/tls","value":{"mode":"SIMPLE","credentialName":"apollo-tls-secret-generic"}}]'

kubectl config use-context kind-starbuck
kubectl patch gateway knative-ingress-gateway -n knative-serving --type=json \
  --patch='[{"op":"add","path":"/spec/servers/0/tls","value":{"mode":"SIMPLE","credentialName":"starbuck-tls-secret-generic"}}]'
```

---

## Step 2 — `helmfile sync`

Deploy **follower first**, then **leader**.

**Starbuck (follower)** — Ephemeral discovery must use HTTPS to the leader:

```bash
cd poc/cs-as-is-plus-bridge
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

**Teardown / reinstall:** `./scripts/teardown-stack.sh`, then repeat steps 2–6.

---

## Step 3 — Keycloak + bridge overlay

One Keycloak on **apollo**. Starbuck: bridge only. Third pass on apollo: both redirect URIs on `cs-bridge`.

| Variable | Apollo (1) | Starbuck (2) | Apollo (3) |
|----------|------------|--------------|------------|
| `SKIP_KEYCLOAK` | unset | `1` | unset |
| `SYNC_KEYCLOAK_REDIRECTS_ONLY` | — | — | `1` |
| `PUBLIC_SCHEME` | `https` | `https` | `https` |
| `PUBLIC_FQDN` | `$APOLLO_FQDN` | `$STARBUCK_FQDN` | `$APOLLO_FQDN` |
| `KEYCLOAK_*_BASE_URL` | default | apollo URLs | — |
| `KEYCLOAK_EXTRA_REDIRECT_URIS` | — | — | starbuck callback |

### 3.1 Apollo — Keycloak + bridge

```bash
kubectl config use-context kind-apollo
unset SKIP_KEYCLOAK

export PUBLIC_SCHEME=https
export PUBLIC_FQDN="${APOLLO_FQDN}"
export CLUSTER_NAME=apollo
export RELEASE_NAME=cs

./scripts/apply-manual-bridge-keycloak.sh
```

### 3.2 Starbuck — bridge only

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

### 3.3 Apollo — both redirect URIs

```bash
kubectl config use-context kind-apollo
cd poc/cs-as-is-plus-bridge

export PUBLIC_SCHEME=https
export PUBLIC_FQDN="${APOLLO_FQDN}"
export KEYCLOAK_EXTRA_REDIRECT_URIS="https://${STARBUCK_FQDN}/iam/bridge/login/callback"
SYNC_KEYCLOAK_REDIRECTS_ONLY=1 ./scripts/apply-manual-bridge-keycloak.sh
```

If needed, add `https://${STARBUCK_FQDN}/iam/bridge/login/callback` in Keycloak Admin → realm `data-exchange` → Clients → `cs-bridge`.

---

## Step 4 — Verify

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

## Step 5 — CS CLI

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

Details: https://carbynestack.io/documentation/getting-started/cli/.

### Login

```bash
java -jar cs.jar login
```

---

## JWT issuer

Istio `RequestAuthentication` expects issuer `${PROTOCOL}://${PARTNER_FQDN}/iam/oauth`. Keep `PARTNER_FQDN_${PLAYER_ID}` = `PUBLIC_FQDN` on that cluster and `PROTOCOL=https` = `PUBLIC_SCHEME=https`.

---

## Optional Helmfile edits

Comment out `0300` (Ephemeral) and/or `0400`–`0450` (Klyshko) in [`helmfile.yaml`](helmfile.yaml) when you only need auth + core services.

---

## See also

| Document | Topic |
|----------|--------|
| [`README.md`](README.md) | Full POC doc (HTTP, troubleshooting) |
| [stack.md](../../getting-started/deployment/manual/stack.md) | Upstream two-cluster TLS |
| [Carbyne Stack platform setup](https://carbynestack.io/documentation/getting-started/deployment/manual/platform-setup/) | Platform install |
