# cert-manager

Issues and renews TLS certificates. Configured here for **Let's Encrypt via DNS-01 using
Cloudflare**, producing a wildcard certificate for `*.k8s.vijaiveerapandian.com` consumed
by the Envoy Gateway listener.

| | |
|---|---|
| Phase | 3 — Networking (steps 4–5) |
| Namespace | `cert-manager` |
| Chart | `jetstack/cert-manager` (https://charts.jetstack.io) |
| Version | v1.21.1 |
| Manifests | `infrastructure/cert-manager/values.yaml`, `clusterissuers.yaml` |
| Depends on | Gateway API CRDs (from Envoy Gateway) — **must exist before install** |
| Depended on by | The `homelab` Gateway's TLS listener |

---

## Why DNS-01

The cluster is behind NAT, so HTTP-01 could never receive an inbound validation request.
Separately, **Let's Encrypt will not issue wildcard certificates over HTTP-01 at all** —
DNS-01 is the only option for `*.k8s.…`.

Validation works by cert-manager writing a `_acme-challenge` TXT record via the Cloudflare
API. Nothing ever connects *to* the cluster; it only needs outbound HTTPS to
`api.cloudflare.com` and `acme-v02.api.letsencrypt.org`.

## Cloudflare API token

Dashboard → **My Profile → API Tokens → Create Token**.

| Setting | Value |
|---|---|
| Permissions | `Zone` · `DNS` · **Edit** |
| Permissions | `Zone` · `Zone` · **Read** |
| Zone Resources | Include → Specific zone → `vijaiveerapandian.com` |
| Client IP Filtering | **Leave empty** — see gotchas |

Both permissions are required. Zone:Read alone lets cert-manager find the zone but not
write the record, which fails as `10000: Authentication error`.

Store it in **both** namespaces — secrets are namespaced and ExternalDNS needs its own copy:

```bash
read -rs CFTOKEN     # paste, enter; nothing echoes to screen or shell history

kubectl -n cert-manager create secret generic cloudflare-api-token \
  --from-literal=api-token="$CFTOKEN"
kubectl -n external-dns create secret generic cloudflare-api-token \
  --from-literal=api-token="$CFTOKEN"

unset CFTOKEN
```

> Never commit this token. It can edit DNS for the real domain. It is also stored
> base64-encoded (i.e. plaintext) in etcd until Phase 9 enables encryption at rest, and it
> is the concrete reason Phase 4 needs a GitOps secrets answer — Sealed Secrets, External
> Secrets Operator or SOPS.

## Install

```bash
helm repo add jetstack https://charts.jetstack.io
helm repo update
helm install cert-manager jetstack/cert-manager \
  -n cert-manager -f infrastructure/cert-manager/values.yaml

kubectl -n cert-manager rollout restart deploy/cert-manager
kubectl -n cert-manager rollout status deploy/cert-manager
```

The restart after enabling Gateway API support is required by the docs — do not skip it.

`infrastructure/cert-manager/values.yaml`:
```yaml
crds:
  enabled: true
config:
  apiVersion: controller.config.cert-manager.io/v1alpha1
  kind: ControllerConfiguration
  gatewayAPI:
    enabled: true
dns01RecursiveNameservers: "1.1.1.1:53,8.8.8.8:53"
dns01RecursiveNameserversOnly: true
```

Always upgrade with `-f`. `helm upgrade` without `-f` or `--set` resets to chart defaults,
which would silently disable `gatewayAPI` and stop certificate issuance.

## ClusterIssuers

`infrastructure/cert-manager/clusterissuers.yaml` defines `letsencrypt-staging` and
`letsencrypt-prod`, identical except for the ACME server URL:

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-staging
spec:
  acme:
    server: https://acme-staging-v02.api.letsencrypt.org/directory
    email: vijai.veerapandian@gmail.com
    privateKeySecretRef:
      name: letsencrypt-staging-account-key
    solvers:
      - dns01:
          cloudflare:
            apiTokenSecretRef:
              name: cloudflare-api-token
              key: api-token
```

```bash
kubectl apply -f infrastructure/cert-manager/clusterissuers.yaml
kubectl get clusterissuer     # both READY=True
```

`READY=True` proves ACME account registration and outbound reach to Let's Encrypt. It does
**not** validate the Cloudflare token — that is first exercised during a challenge.

## Verify

```bash
kubectl -n cert-manager get pods                                    # 3 pods Running
kubectl -n cert-manager logs deploy/cert-manager | grep 'enabled controllers'
```

**`gateway-shim` must appear in the enabled-controllers list.** That single line is the
test for Gateway API support.

```bash
kubectl -n cert-manager logs deploy/cert-manager | grep 'dns01 nameservers'
```
Must show `1.1.1.1:53`, `8.8.8.8:53` — not `10.96.0.10:53`.

---

## Gotchas

These cost about an hour on first setup. All three are silent failures.

### 1. `ExperimentalGatewayAPISupport` no longer exists

Widely copied from older guides, and **removed in cert-manager 1.15**. On 1.21 the flag is
accepted into the container args and then ignored — so it looks correct in
`kubectl get deploy -o yaml` while doing nothing. The only symptom is `gateway-shim`
missing from the enabled-controllers list, and no Certificate ever being created.

The correct setting is `config.gatewayAPI.enabled=true`.

### 2. DNS-01 self-check against CoreDNS hangs

By default cert-manager uses the cluster resolver (`10.96.0.10:53`) to verify the TXT
record has propagated. CoreDNS caches negative lookups and is a poor path to authoritative
external DNS, so the record gets written to Cloudflare and cert-manager then waits
indefinitely, reporting only `Waiting for DNS-01 challenge propagation`.

Fixed by `dns01RecursiveNameservers` / `dns01RecursiveNameserversOnly` above.

### 3. Cloudflare token scope

A token can be valid and active while having no useful permissions. `/user/tokens/verify`
returning success proves only that the token exists.

Test the actual capability:
```bash
TOKEN=$(kubectl -n cert-manager get secret cloudflare-api-token -o jsonpath='{.data.api-token}' | base64 -d)

curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.cloudflare.com/client/v4/zones" | jq '{success, zones: [.result[]? | {name,id}]}'

curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/<ZONE_ID>/dns_records?per_page=1" | jq '.success'
```
The second must return `true`. If it does not, the token is missing `Zone → DNS → Edit`.

Editing a token's permissions **does not change its value**, so the Kubernetes secrets stay
valid — no recreation and no restart needed.

### 4. Client IP filtering is a time bomb

Cloudflare tokens can be restricted by source IP. The cluster and workstation NAT to the
same public address so it appears to work, but:

- Residential IPs rotate. When yours changes, renewals fail — and certificates renew at
  ~60 days, so you discover it as an expired-cert outage months later.
- If nodes prefer IPv6 egress, an IPv4 filter never matches even though a laptop `curl` does.

Leave it empty. The token is already scoped to one zone with DNS-only rights.

### 5. Backoff after repeated failures

cert-manager backs off exponentially. After fixing a credential problem it may not retry
for many minutes. Force a fresh attempt:

```bash
kubectl -n envoy-gateway-system delete certificaterequest \
  -l cert-manager.io/certificate-name=homelab-wildcard-tls
```

Safe — it discards a failed attempt, not the `Certificate`.

## Staging → production

**Both ClusterIssuers are kept permanently.** Staging costs nothing — two objects and an
account key, no pods — and is what you want whenever issuance itself changes: a new domain,
a different solver, or debugging a renewal. Do not delete it during cleanup.

Always issue against staging first. Let's Encrypt permits **5 duplicate certificates per
week per hostname**; a few failed production attempts lock that name out for a full week
with no appeal. Staging certificates are untrusted, so a browser warning naming
*(STAGING) Let's Encrypt* is the success signal.

Promote:
```bash
kubectl -n envoy-gateway-system annotate gateway homelab \
  cert-manager.io/cluster-issuer=letsencrypt-prod --overwrite
kubectl -n envoy-gateway-system delete secret homelab-wildcard-tls
kubectl -n envoy-gateway-system get certificate -w
```

Deleting the secret forces reissue. Then update `gateway.yaml` so the file matches.

## Troubleshooting

| Symptom | Cause |
|---|---|
| No `Certificate` created | `gateway-shim` disabled — check enabled-controllers |
| `Waiting for DNS-01 challenge propagation` forever | Self-check against CoreDNS |
| `10000: Authentication error` | Token lacks `Zone → DNS → Edit`, or IP filter mismatch |
| `zone not found` | Token missing `Zone → Zone → Read`, or wrong zone scope |
| Stuck after fixing credentials | Exponential backoff — delete the CertificateRequest |
| Renewal fails months later | Rotated IP behind a client-IP filter, or revoked token |

```bash
kubectl describe challenge -A | tail -40
kubectl get order,challenge,certificaterequest -A
dig +short TXT _acme-challenge.k8s.vijaiveerapandian.com
```

## Maintenance

Renewal is automatic at ~60 days and **fails silently**. Phase 6 must add a Prometheus
alert on `Certificate` expiry. Phase 10's default-deny egress must explicitly allow
outbound to Cloudflare and Let's Encrypt, or renewals stop.
