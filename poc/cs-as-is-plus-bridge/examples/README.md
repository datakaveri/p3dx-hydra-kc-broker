# CS CLI `~/.cs/config` examples

- **`cs-config.json`** — Only fields supported by **older** `cs.jar` builds (no `thymusServiceUrl`, no explicit OAuth endpoint URIs). Use this if login fails with `UnrecognizedPropertyException`.

- **`cs-config.cli-current.json`** — Matches **`cli/`** in this repo (`VcpConfiguration` includes Thymus + OAuth URLs). The **`oauth2ClientId`** field is a deliberate placeholder (**`REFRESH_USE_…`**); replace it using **`../scripts/print-thymus-oauth-client-id.sh`** (or **`kubectl get secret thymus-client-secret …`**) or login will hit Hydra **`invalid_client`**. Omit **`thymusServiceUrl`** if your **`cs.jar`** rejects unknown JSON keys — use **`cs-config.json`** instead.

- **`cs-config.single-vcp.template.json`** — One VC provider (`id: 1`) only. Replace **`$PROTOCOL`** (`http` or `https`), **`$VCP_FQDN`** (same host as **`PARTNER_FQDN_0`** / ingress), **`$VCP_OAUTH2_CLIENT_ID`** (`kubectl get secret thymus-client-secret -n default -o jsonpath='{.data.CLIENT_ID}' | base64 -d`). For **`cs.jar`** that rejects unknown JSON keys, use **`cs-config.single-vcp.legacy.template.json`** instead (drops Thymus + explicit OAuth URIs).

- **`cs-config.https.two-vcp.template.json`** — Two-cluster HTTPS template (`PROTOCOL=https`, `TLS_ENABLED=true`). Replace **`$APOLLO_FQDN`** / **`$STARBUCK_FQDN`** with the sslip.io hostnames matching your MetalLB IPs, and fill **`$APOLLO_OAUTH2_CLIENT_ID`** / **`$STARBUCK_OAUTH2_CLIENT_ID`** from `../scripts/print-thymus-oauth-client-id.sh kind-apollo kind-starbuck`. Keep `noSslValidation: true` for self-signed certs. Omit `thymusServiceUrl` if your `cs.jar` rejects unknown JSON keys.
