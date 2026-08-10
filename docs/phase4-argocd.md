# Phase 4 — GitOps with Argo CD

Install Argo CD and point it at this repo. Nothing is deployed through it yet — that is
Phase 5.

| | |
|---|---|
| Chart | `argo/argo-cd`, namespace `argocd` |
| URL | `https://argocd.k8s.vijaiveerapandian.com` |
| TLS | `server.insecure=true`; the Phase 3 Gateway terminates TLS |
| Manifests | `infrastructure/argocd/`, `bootstrap/root-app.yaml` |
| Secrets | Created by hand, listed below |

**Phase 4 is not CKS.** GitOps is not on the curriculum — this phase exists so the
security phases that follow are commits rather than kubectl sessions. Keep it small.

Next: **`docs/phase5-wallpaper-app.md`** deploys the first application.

---

## 1. Install

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update
helm show values argo/argo-cd | grep -n -A5 insecure   # confirm the key first
```

`infrastructure/argocd/values.yaml`:
```yaml
global:
  domain: argocd.k8s.vijaiveerapandian.com

configs:
  params:
    server.insecure: true   # TLS is terminated at the Gateway

server:
  ingress:
    enabled: false          # Gateway API only — no Ingress in this cluster
```

```bash
helm install argocd argo/argo-cd \
  -n argocd --create-namespace -f infrastructure/argocd/values.yaml

kubectl -n argocd rollout status deploy/argocd-server
```

## 2. Expose it

`infrastructure/argocd/httproute.yaml`:
```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: argocd
  namespace: argocd
spec:
  parentRefs:
    - name: homelab
      namespace: envoy-gateway-system
  hostnames:
    - "argocd.k8s.vijaiveerapandian.com"
  rules:
    - backendRefs:
        - name: argocd-server
          port: 80
```

Port **80**, not 443 — `server.insecure` means argocd-server speaks plain HTTP and the
Gateway handles TLS.

```bash
kubectl apply -f infrastructure/argocd/httproute.yaml
dig +short argocd.k8s.vijaiveerapandian.com        # 192.168.2.200
```

ExternalDNS creates the record; the Phase 3 wildcard certificate already covers the name.

## 3. Log in

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

Browse to the URL, user `admin`. Install the CLI and rotate the password:

```bash
curl -sSL -o /tmp/argocd \
  https://github.com/argoproj/argo-cd/releases/latest/download/argocd-linux-amd64
sudo install -m 555 /tmp/argocd /usr/local/bin/argocd

argocd login argocd.k8s.vijaiveerapandian.com --grpc-web
argocd account update-password
kubectl -n argocd delete secret argocd-initial-admin-secret
```

`--grpc-web` is required — argocd-server serves HTTP and gRPC on one port, and gRPC does
not survive a proxy that terminates TLS and speaks HTTP/1.1 to the backend. Without it the
CLI hangs.

> **Change the password before deleting the secret.** The plaintext exists nowhere else;
> `argocd-secret` holds only a bcrypt hash. If you delete it first, reset with:
> ```bash
> kubectl -n argocd patch secret argocd-secret \
>   -p '{"data": {"admin.password": null, "admin.passwordMtime": null}}'
> kubectl -n argocd rollout restart deploy/argocd-server
> ```

## 4. Repository access

Argo CD needs read access to **`onpremk8s`**, which holds the Application manifests.
`wallpaper-app` is public and needs nothing.

If `onpremk8s` is private:
```bash
argocd repo add https://github.com/vijai-veerapandian/onpremk8s.git \
  --username vijai-veerapandian --password '<GITHUB_PAT>'
argocd repo list
```

## 5. App-of-apps root

One Application that watches a directory of other Applications. Adding an app becomes
"commit a file", not "run kubectl".

`bootstrap/root-app.yaml`:
```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: root
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/vijai-veerapandian/onpremk8s.git
    targetRevision: main
    path: bootstrap/apps
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  syncPolicy:
    syncOptions:
      - CreateNamespace=true
```

```bash
mkdir -p bootstrap/apps
kubectl apply -f bootstrap/root-app.yaml
argocd app list
```

Applied by hand exactly once — from here everything else arrives through git.

---

## Secrets — created by hand, deliberately

| Secret | Namespace | Contents |
|---|---|---|
| `cloudflare-api-token` | `cert-manager` | Cloudflare API token (DNS-01) |
| `cloudflare-api-token` | `external-dns` | same token, second copy |
| `wallpaper-app-secret` | `wallpaper-app` | Flask `SECRET_KEY` |
| Argo CD repo credential | `argocd` | GitHub PAT, only if `onpremk8s` is private |

None are committed. Recreate them by hand after a cluster rebuild — that is the whole
procedure.

**Phase 8 is the control that matters here**: `EncryptionConfiguration` on the API server
so these are encrypted at rest in etcd rather than base64-encoded plaintext.

---

## Deferred, and why

Recorded so these are not relitigated.

**Vault + External Secrets Operator.** Considered and dropped. Not on the CKS curriculum,
and it is a large amount of machinery for four secrets: install, init, five unseal keys,
Kubernetes auth, policies, ESO, a ClusterSecretStore and an ExternalSecret per namespace —
plus **manual unsealing after every node reboot, permanently**. Phase 8's encryption at
rest is the real control. If committing secrets to git ever becomes a genuine need,
**Sealed Secrets** is one controller and one CLI, not a distributed system.

**Adopting the Phase 3 stack into Argo CD.** MetalLB, Envoy Gateway, cert-manager and
ExternalDNS stay hand-managed. They work, they are documented in `docs/phase3-*.md`, and
they change rarely. Adoption would mean reconstructing values files for charts installed
with defaults, and a mis-pruned `Gateway` takes down the ingress path — including Argo CD's
own UI. High risk, low marginal learning.

**Argo CD Image Updater.** Deploys are manual tag bumps. Avoids a second controller
holding git write credentials, and sidesteps a deadlock with branch protection: its
write-back pushes straight to `main`, which protection rejects. If manual bumps become
tedious, the next step is CI opening a PR — not Image Updater.

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| Argo CD pods `Pending` | Control-planes are tainted; pods land on dp1/dp2 |
| CLI hangs | Missing `--grpc-web` |
| UI unreachable | Check the HTTPRoute status, then `dig` the hostname |
| `ImagePullBackOff / unauthorized` | GHCR package still private |
| Pod `Pending`, PVC `Pending` | Normal — `local-path` binds on first consumer. If the *pod* is stuck, `describe` it |
| App `OutOfSync` unexpectedly | `argocd app diff <app>`, then check argocd-repo-server logs |
| Repo `authentication required` | PAT expired or wrong scope |
