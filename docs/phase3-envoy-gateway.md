# Envoy Gateway

Gateway API controller. Turns `Gateway` and `HTTPRoute` resources into a running Envoy
proxy fleet. This cluster is **Gateway API only** — no Ingress controller is installed, so
every chart must have its Ingress disabled and be fronted by a hand-written `HTTPRoute`.

| | |
|---|---|
| Phase | 3 — Networking (step 2) |
| Namespace | `envoy-gateway-system` |
| Chart | `oci://docker.io/envoyproxy/gateway-helm` |
| Version | **v1.8.3** (pinned) |
| Manifests | `infrastructure/envoy-gateway/gatewayclass.yaml`, `gateway.yaml` |
| Depends on | MetalLB (for the proxy Service address) |
| Depended on by | cert-manager gateway-shim, ExternalDNS, everything with an `HTTPRoute` |

Chosen over NGINX Gateway Fabric and Traefik for its `SecurityPolicy` CRDs (JWT/OIDC,
rate limiting) and native Envoy metrics/traces. Cilium was ruled out — it requires
replacing Calico as the CNI.

---

## Install

```bash
helm install eg oci://docker.io/envoyproxy/gateway-helm \
  --version v1.8.3 \
  -n envoy-gateway-system --create-namespace

kubectl -n envoy-gateway-system rollout status deploy/envoy-gateway
```

Pin the version. An unpinned upgrade can move the bundled Gateway API CRDs underneath you.

### Gateway API CRDs

**Envoy Gateway owns them. Do not install them from upstream.**

The chart vendors CRDs built from an unreleased upstream commit — `helm template` reports
`bundle-version: v1.5.0-dev`, which is not a downloadable release tag, so no upstream
`standard-install.yaml` matches it exactly. Applying upstream CRDs over the top risks
*downgrading* fields the controller was built against: routes still attach, but specific
fields quietly stop working.

Check what is installed:
```bash
kubectl get crd gateways.gateway.networking.k8s.io \
  -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}{"\n"}'
```

> **Open item.** This cluster reports `v1.5.1` (a released patch of the same 1.5 line)
> rather than `v1.5.0-dev`, so something other than the chart may have installed them.
> Same minor line, so compatible and working — but ownership should be confirmed before
> Argo CD adopts this in Phase 4:
> ```bash
> kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations}' | tr ',' '\n'
> ```
> `meta.helm.sh/release-name: eg` means the chart owns them.

## GatewayClass

**v1.8.3 does not create one.** `kubectl get gatewayclass` returns nothing after install
and you must create it yourself.

`infrastructure/envoy-gateway/gatewayclass.yaml`:
```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
```

```bash
kubectl apply -f infrastructure/envoy-gateway/gatewayclass.yaml
kubectl get gatewayclass eg -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}{"\n"}'
```

Must print `True`. An unaccepted GatewayClass produces no error on the Gateway — it simply
never programs, which is unpleasant to debug backwards.

## The Gateway

`infrastructure/envoy-gateway/gateway.yaml`:
```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: homelab
  namespace: envoy-gateway-system
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt-prod
spec:
  gatewayClassName: eg
  listeners:
    - name: https
      protocol: HTTPS
      port: 443
      hostname: "*.k8s.vijaiveerapandian.com"
      tls:
        mode: Terminate
        certificateRefs:
          - name: homelab-wildcard-tls
      allowedRoutes:
        namespaces:
          from: All
```

The `cert-manager.io/cluster-issuer` annotation is the entire cert-manager integration —
the gateway-shim reads the listener hostname and creates the `Certificate` that produces
`homelab-wildcard-tls`. You never author a `Certificate` yourself. See `phase3-cert-manager.md`.

## Verify

```bash
kubectl -n envoy-gateway-system get gateway homelab
kubectl -n envoy-gateway-system get svc
kubectl -n envoy-gateway-system get certificate
```

Working state:
```
NAME      CLASS   ADDRESS         PROGRAMMED
homelab   eg      192.168.2.200   True

NAME                                          TYPE           EXTERNAL-IP
envoy-envoy-gateway-system-homelab-194816b2   LoadBalancer   192.168.2.200
envoy-gateway                                 ClusterIP      <none>
```

**Two different services, easily confused.** `envoy-gateway` (ClusterIP, ports 18000+) is
the *controller* and never gets an external IP. The data-plane proxy is
`envoy-<namespace>-<gateway-name>-<hash>` and only appears once the Gateway programs.

## Attaching a route

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: my-app
  namespace: my-namespace
spec:
  parentRefs:
    - name: homelab
      namespace: envoy-gateway-system
  hostnames:
    - "my-app.k8s.vijaiveerapandian.com"
  rules:
    - backendRefs:
        - name: my-app
          port: 80
```

ExternalDNS creates the matching Cloudflare record automatically — see `phase3-external-dns.md`.

---

## Gotchas

**The chicken-and-egg on first boot.** A Gateway whose `certificateRefs` names a secret
that does not exist yet reports:
```
Message: No valid secrets exist: certificate refs 0: Secret ... does not exist.
Reason:  InvalidCertificateRef
```
and `Programmed: False / AddressNotAssigned`. This is *expected* while cert-manager is
still issuing. It resolves itself once the secret appears. If it persists, the problem is
in cert-manager, not here — check that the `gateway-shim` controller is actually running.

**`from: All` is permissive.** Any namespace may publish itself on this Gateway. Tighter
is `from: Selector` with a label such as `gateway-access: "true"`, applied per namespace.
Revisit in Phase 12.

**TLS secret namespace.** The certificate secret must live in the Gateway's namespace.
cert-manager places it there automatically; cross-namespace `certificateRefs` require a
`ReferenceGrant`.

## Troubleshooting

| Symptom | Check |
|---|---|
| `PROGRAMMED=False`, `AddressNotAssigned` | Listener conditions — usually the TLS secret is missing |
| `InvalidCertificateRef` | cert-manager gateway-shim not running, or challenge failing |
| No proxy Service | Gateway has not programmed; fix the listener first |
| Proxy Service `<pending>` | MetalLB — see `phase3-metallb.md` |
| GatewayClass not `Accepted` | Controller not running, or `controllerName` typo |
| Route not attached | Namespace not permitted by `allowedRoutes`, or hostname outside the listener's wildcard |

Useful:
```bash
kubectl -n envoy-gateway-system describe gateway homelab | tail -40
kubectl get httproute -A -o wide
```
