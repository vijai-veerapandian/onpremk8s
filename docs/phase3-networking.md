# Phase 3 — Networking

Orchestration doc. The order, the end-to-end test, and the cleanup. Per-component detail
lives in the linked runbooks — this file does not repeat it.

**Outcome:** any workload gets a public hostname under `*.k8s.vijaiveerapandian.com` with a
trusted TLS certificate, by writing one `HTTPRoute`. No Ingress controller involved.

| Decided | |
|---|---|
| Gateway controller | Envoy Gateway v1.8.3 |
| TLS | Let's Encrypt DNS-01 via Cloudflare, wildcard `*.k8s.vijaiveerapandian.com` |
| DNS | ExternalDNS, Cloudflare provider, `gateway-httproute` source |
| Load balancer | MetalLB L2, pool `192.168.2.200-192.168.2.220` |

---

## Order

The dependencies are real. Installing out of order produces silent failures, not errors.

| # | Component | Runbook | Why here |
|---|---|---|---|
| 1 | MetalLB | [phase3-metallb.md](phase3-metallb.md) | Nothing depends on it; everything with a LoadBalancer needs it |
| 2 | Envoy Gateway | [phase3-envoy-gateway.md](phase3-envoy-gateway.md) | **Installs the Gateway API CRDs** |
| 3 | Cloudflare token secret | [phase3-cert-manager.md](phase3-cert-manager.md) | Needed by both cert-manager and ExternalDNS |
| 4 | cert-manager | [phase3-cert-manager.md](phase3-cert-manager.md) | Needs the Gateway API CRDs present **at startup** |
| 5 | ClusterIssuers | [phase3-cert-manager.md](phase3-cert-manager.md) | staging + prod |
| 6 | Gateway | [phase3-envoy-gateway.md](phase3-envoy-gateway.md) | Needs a GatewayClass, an issuer, and MetalLB |
| 7 | ExternalDNS | [phase3-external-dns.md](phase3-external-dns.md) | Needs HTTPRoutes and a programmed Gateway |

Two ordering traps:

- **cert-manager after Envoy Gateway.** With Gateway API support on, cert-manager watches
  `Gateway` resources at startup. If the CRDs are absent it disables the gateway-shim
  controller and does not recover when they later appear.
- **Do not install Gateway API CRDs from upstream.** Envoy Gateway vendors its own. See
  [phase3-envoy-gateway.md](phase3-envoy-gateway.md).

## Smoke test

Run after step 7, while the Gateway is still on `letsencrypt-staging`.

```bash
kubectl create deploy web-test --image=nginx
kubectl expose deploy web-test --port=80

kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web-test
  namespace: default
spec:
  parentRefs:
    - name: homelab
      namespace: envoy-gateway-system
  hostnames:
    - "test.k8s.vijaiveerapandian.com"
  rules:
    - backendRefs:
        - name: web-test
          port: 80
EOF
```

Check in this order — each isolates one component, so a failure points at the right runbook:

```bash
# 1. Route attached to the Gateway?
kubectl get httproute web-test -o yaml | grep -A20 status
#    Accepted=True and ResolvedRefs=True

# 2. ExternalDNS created the record? (60s reconcile)
kubectl -n external-dns logs deploy/external-dns --since=3m | grep -i 'test\.k8s'

# 3. Live in public DNS?
dig +short test.k8s.vijaiveerapandian.com        # 192.168.2.200

# 4. Serving?
curl -kv https://test.k8s.vijaiveerapandian.com  # nginx page, (STAGING) Let's Encrypt
```

`-k` is required on staging. The untrusted-certificate warning **is** the pass condition.

## Promote to production certificates

Only once the smoke test is fully green.

```bash
kubectl -n envoy-gateway-system annotate gateway homelab \
  cert-manager.io/cluster-issuer=letsencrypt-prod --overwrite

kubectl -n envoy-gateway-system delete secret homelab-wildcard-tls
kubectl -n envoy-gateway-system get certificate -w
```

Deleting the secret forces reissue. Then, with no `-k`:

```bash
curl -v https://test.k8s.vijaiveerapandian.com
```

Update `infrastructure/envoy-gateway/gateway.yaml` to say `letsencrypt-prod` so the file
matches the cluster.

## Cleanup

**Order matters: delete the `HTTPRoute` first.** ExternalDNS reconciles every 60s — remove
the Cloudflare record while the route still exists and it will be recreated.

### 1. Test workloads

```bash
kubectl delete httproute web-test
kubectl delete deploy,svc web-test

# the MetalLB smoke test from step 1 leaves its own objects
kubectl get deploy,svc -A | grep -E 'test|nginx'
kubectl delete deploy,svc nginx-test        # if present
```

`nginx-test` matters beyond tidiness: it holds a MetalLB address from a 21-address pool,
it will show as untracked drift once Argo CD arrives in Phase 4, and it is an unhardened
root workload that will surface as a `restricted` violation in Phase 11.

### 2. Failed certificate attempts

Failed issuance leaves `Order` and `Challenge` objects behind. Stale challenges are what
orphan `_acme-challenge` TXT records in Cloudflare.

```bash
kubectl get certificaterequest,order,challenge -A

# identify the live one before deleting anything
kubectl -n envoy-gateway-system get certificaterequest \
  -l cert-manager.io/certificate-name=homelab-wildcard-tls
```

The most recent `APPROVED=True, READY=True` request backs the live certificate — keep it.
Delete failed ones by name. Do not blanket-delete.

### 3. Cloudflare records

Three kinds, not one:

```bash
TOKEN=$(kubectl -n external-dns get secret cloudflare-api-token -o jsonpath='{.data.api-token}' | base64 -d)

curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/<ZONE_ID>/dns_records?per_page=100" \
  | jq -r '.result[] | select(.name | contains("k8s.")) | "\(.type)\t\(.name)\t\(.content)"'
```

| Record | Source | Action |
|---|---|---|
| `A test.k8s.…` | ExternalDNS | Delete |
| `TXT a-test.k8s.…` | ExternalDNS ownership registry | Delete — **together with the A record** |
| `TXT _acme-challenge.k8s.…` | cert-manager DNS-01 | Normally auto-removed; delete if orphaned |

The TXT companion is how ExternalDNS knows it owns a record. Orphaned ones accumulate
silently under `policy: upsert-only`, since nothing ever prunes them.

### 4. Revert debug logging

```bash
kubectl -n external-dns logs deploy/external-dns | grep -o 'LogLevel:[a-z]*'
```

If `debug`, remove `logLevel` from the values file and `helm upgrade -f` again. Left on, it
logs every zone-matching decision every 60 seconds and will bury Phase 6's log pipeline.

### 5. Reconcile repo against cluster

The step that Phase 4 depends on — Argo CD deploys from these files.

```bash
helm get values metallb -n metallb-system
helm get values eg -n envoy-gateway-system
helm get values cert-manager -n cert-manager
helm get values external-dns -n external-dns
```

Compare each against `infrastructure/*/values.yaml`.

## End state

```bash
kubectl get pods -A | grep -E 'metallb|envoy|cert-manager|external-dns'
kubectl get gateway,gatewayclass,certificate -A
kubectl get ipaddresspool,l2advertisement -n metallb-system
kubectl get clusterissuer
kubectl get deploy,svc,httproute -A | grep -E 'test|nginx'      # must be empty
```

| Namespace | Expected |
|---|---|
| `metallb-system` | controller, 5 speakers, frr-k8s set |
| `envoy-gateway-system` | envoy-gateway controller + `homelab` proxy pod |
| `cert-manager` | controller, webhook, cainjector |
| `external-dns` | 1 pod |

Plus `GatewayClass eg` Accepted, `Gateway homelab` Programmed on `192.168.2.200`,
`homelab-wildcard-tls` Ready against **prod**, and both ClusterIssuers Ready.

**Both issuers are retained deliberately.** `letsencrypt-staging` costs nothing to keep —
no pods, just two objects and an account key — and is what you want any time issuance
itself changes: a second domain, a different solver, mTLS work in Phase 13, or debugging a
renewal. The wildcard covers every `*.k8s.` hostname, so Let's Encrypt rate limits are not
the reason to keep it; iteration safety is.

## Settled afterwards

- **This stack stays hand-managed.** Phase 4 deliberately does not adopt it into Argo CD —
  it works, it is documented here, and it changes rarely. Adoption would mean
  reconstructing values files for charts installed with defaults, and a mis-pruned
  `Gateway` takes down the ingress path including Argo CD's own UI.
- **The Cloudflare token stays a hand-created Secret**, in both namespaces. Vault and
  Sealed Secrets were considered and dropped — see the deferred section under Phase 4 in
  `backlog.md`. Phase 8's encryption at rest is the control that matters for it.
- **Gateway API CRD ownership** was never confirmed. The cluster reports
  `bundle-version v1.5.1` while the chart template reports `v1.5.0-dev`. It works, and
  nothing now depends on knowing — but if the Envoy Gateway chart is ever upgraded, check
  first:
  ```bash
  kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations}' | tr ',' '\n'
  ```
  `meta.helm.sh/release-name: eg` means the chart owns them.
