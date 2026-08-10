# ExternalDNS

Watches `HTTPRoute` resources and creates the matching Cloudflare DNS records
automatically, pointing at the Gateway's MetalLB address. The equivalent of the
ExternalDNS + Route53 pattern used on EKS.

| | |
|---|---|
| Phase | 3 — Networking (step 7) |
| Namespace | `external-dns` |
| Chart | `external-dns/external-dns` (https://kubernetes-sigs.github.io/external-dns/) |
| Image | `registry.k8s.io/external-dns/external-dns:v0.21.0` |
| Manifests | `infrastructure/external-dns/values.yaml` |
| Provider | Cloudflare |
| Managed zone | `vijaiveerapandian.com` — must be the **zone**, not the subdomain (see gotchas) |
| Depends on | Envoy Gateway (HTTPRoutes to watch), Cloudflare token secret |

---

## Not the same thing as CoreDNS

A common confusion worth stating plainly.

**CoreDNS** resolves names *for pods inside the cluster* — the `cluster.local` zone. Every
pod's `/etc/resolv.conf` points at its ClusterIP (`10.96.0.10`). It is already running and
is unrelated to this.

**ExternalDNS** publishes records to *public* DNS so browsers and other machines can
resolve `argocd.k8s.vijaiveerapandian.com` to `192.168.2.200`. Your laptop never talks to
CoreDNS.

The two connect at one point: CoreDNS forwards anything outside `cluster.local` upstream to
the node's resolver. So a pod resolving one of these public hostnames gets the MetalLB
address and hairpins out to the LAN and back in. **Inside the cluster, prefer the service
name** (`argocd-server.argocd.svc.cluster.local`) over the public hostname.

## Prerequisite — token secret

ExternalDNS needs its own copy of the Cloudflare token; secrets are namespaced. Created
alongside cert-manager's — see `phase3-cert-manager.md` for the required token permissions.

```bash
kubectl get secrets -A --field-selector metadata.name=cloudflare-api-token
```
Expect two rows: `cert-manager` and `external-dns`.

## Install

`infrastructure/external-dns/values.yaml`:
```yaml
provider:
  name: cloudflare
sources:
  - gateway-httproute
domainFilters:
  - vijaiveerapandian.com     # the ZONE, not k8s.vijaiveerapandian.com — see gotchas
policy: upsert-only
txtOwnerId: onprem-k8s
env:
  - name: CF_API_TOKEN
    valueFrom:
      secretKeyRef:
        name: cloudflare-api-token
        key: api-token
```

```bash
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/
helm repo update

helm install external-dns external-dns/external-dns \
  -n external-dns -f infrastructure/external-dns/values.yaml

kubectl -n external-dns rollout status deploy/external-dns
```

`provider` accepts either a string or an object in this chart
(`# @schema type: [object, string]`); the object form above is used here. Confirm with
`helm show values external-dns/external-dns | grep -A8 '^provider'` if the chart is upgraded.

## Verify

```bash
kubectl -n external-dns logs deploy/external-dns --tail=40
```

The startup config dump is the check. Confirm these values:

| Field | Expected |
|---|---|
| `Sources` | `[gateway-httproute]` |
| `Provider` | `cloudflare` |
| `DomainFilter` | `[k8s.vijaiveerapandian.com]` |
| `Policy` | `upsert-only` |
| `TXTOwnerID` | `onprem-k8s` |
| `Registry` | `txt` |
| `CloudflareProxied` | `false` |

Then two log lines that matter:

```
Created GatewayAPI client https://10.96.0.1:443
All records are already up to date
```

The first proves RBAC for `HTTPRoute` is working — without it you would see
`httproutes.gateway.networking.k8s.io is forbidden`. The second is correct when no
`HTTPRoute` exists yet; nothing is created until one does.

## The four safety rails

Each prevents a specific failure. None are optional.

**`domainFilters: vijaiveerapandian.com`** — restricts ExternalDNS to this one zone, out of
the three on the Cloudflare account. It **cannot** be narrowed to the `k8s.` subdomain;
that breaks zone matching entirely (see gotchas). So this rail is weaker than intended, and
the two below carry more weight as a result.

**`policy: upsert-only`** — it may create and update, **never delete**. Now the most
important control, since the domain filter spans the whole zone including the live website.
Do not switch to `sync` casually.

**`CloudflareProxied: false`** — grey cloud, DNS-only. This is the chart default, so no
flag is needed (see gotchas). Cloudflare cannot proxy to an RFC1918 address, and proxying
would terminate TLS at Cloudflare, discarding the certificate cert-manager issued.

**`txtOwnerId: onprem-k8s`** — ExternalDNS tracks ownership with companion TXT records. A
distinct ID stops it fighting anything else that ever manages the zone.

## Usage

Records are created from `HTTPRoute` hostnames. No annotation is needed:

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

Reconciliation runs every 60s (`Interval:1m0s`).

---

## Gotchas

**`domainFilters` filters hosted zones, not just records.** The single most confusing
failure here. Setting it to `k8s.vijaiveerapandian.com` — a subdomain of the zone — makes
every zone fail the filter, so ExternalDNS ends up with nowhere to write and silently skips
every record:

```
zone "vijaiveerapandian.com" not in domain filter
Skipping record "test.k8s.vijaiveerapandian.com" because no hosted zone matching record DNS Name was detected
```

It must name the actual Cloudflare **zone**. Cloudflare cannot delegate `k8s.` as its own
zone on a standard plan, so there is no configuration that keeps both a subdomain-tight
filter and a working setup — `upsert-only` plus TXT ownership are what compensate.

**At `info` level this failure is invisible.** With an empty plan ExternalDNS logs only
`All records are already up to date` — indistinguishable from a healthy idle loop, and easy
to mistake for a hung process. Any time records are not appearing, go straight to debug:

```bash
helm upgrade external-dns external-dns/external-dns \
  -n external-dns -f infrastructure/external-dns/values.yaml --set logLevel=debug

kubectl -n external-dns logs deploy/external-dns | grep -o 'LogLevel:[a-z]*'   # confirm it applied
kubectl -n external-dns logs -f deploy/external-dns | cut -c1-250
```

Debug prints the zone-matching decisions and a line like
`Endpoints generated from HTTPRoute default/web-test: [test.k8s.vijaiveerapandian.com 0 IN A 192.168.2.200]`,
which separates "source produced nothing" from "source worked, provider rejected it".
Revert to `info` afterwards — it is noisy.

**`--cloudflare-proxied=false` crashes the pod.** ExternalDNS parses flags with kingpin,
which does not accept `=false` on a boolean in that form. Passing it via `extraArgs`
produces an immediate `CrashLoopBackOff`:

```
level=fatal msg="flag parsing error: unexpected false"
```

Since `CloudflareProxied` already defaults to `false`, drop the flag entirely. If it must
be explicit, kingpin's negation form is `--no-cloudflare-proxied` — verify with
`helm template` before applying.

**`--dry-run` will not catch this.** The chart ships a JSON schema, so a dry-run validates
value *shapes* but cannot know a flag value is invalid to the binary. Inspect the rendered
args instead:

```bash
helm template external-dns external-dns/external-dns \
  -n external-dns -f infrastructure/external-dns/values.yaml | grep -A20 'args:'
```

**Public records expose internal addressing.** Anyone querying
`argocd.k8s.vijaiveerapandian.com` learns you run `192.168.2.200`. Accepted deliberately
for convenience — it works from any device with no local configuration. The
security-conscious alternative is split-horizon: Cloudflare holds only the ACME TXT
challenges, and A records live in router DNS or `/etc/hosts`.

**Proxied records break everything.** If a record is ever flipped to orange-cloud, TLS is
terminated at Cloudflare and traffic proxied to an unreachable private IP. The symptom is
a Cloudflare error page with nothing in cluster logs.

**Same token, same IP-filter caveat as cert-manager.** See `phase3-cert-manager.md`, gotcha 4.

**`upsert-only` leaves orphans.** Stale records accumulate as routes come and go. Audit the
zone occasionally, or move to `sync` once confident.

## Troubleshooting

| Symptom | Cause |
|---|---|
| `CrashLoopBackOff`, `flag parsing error` | Bad `extraArgs` — check rendered args |
| No records created, logs quiet at `info` | `domainFilters` set to a subdomain instead of the zone — enable debug |
| `zone ... not in domain filter` | Same as above — the filter must name the Cloudflare zone |
| No records created | No `HTTPRoute`, or hostname outside the zone |
| `httproutes... is forbidden` | Gateway API RBAC missing from the chart |
| `Authentication error` | Token lacks `Zone → DNS → Edit` — see `phase3-cert-manager.md` |
| Record created, wrong IP | Gateway address changed; check the proxy Service |
| Record not deleted | Expected under `upsert-only` |
| Ignores Ingress objects | By design — `sources` is `gateway-httproute` only |
