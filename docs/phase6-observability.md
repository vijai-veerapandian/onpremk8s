# Phase 6 — Observability

Metrics, dashboards and alerting. Also the destination for everything the security track
emits — audit logs (Phase 9), policy reports (Phase 13), vulnerability reports (Phase 14)
and Falco events (Phase 16).

| | |
|---|---|
| Chart | `prometheus-community/kube-prometheus-stack` |
| Namespace | `monitoring` |
| Grafana | `https://grafana.k8s.vijaiveerapandian.com` |
| Manifests | `observability/kube-prometheus-stack/` |
| Storage | `local-path` — **retention limits matter, see below** |

One chart brings Prometheus Operator, Prometheus, Alertmanager, Grafana, node-exporter,
kube-state-metrics, and a large set of default dashboards and alert rules.

**Part 1 (metrics) is the core.** Part 2 (logs) is needed before Phase 9. Everything else
is deferred.

---

## Part 0 — metrics-server

Separate from Prometheus and often confused with it.

| | Serves | Used by |
|---|---|---|
| **metrics-server** | Kubernetes Metrics API (`metrics.k8s.io`) | `kubectl top`, HPA |
| **Prometheus** | its own time-series store | dashboards, alerting, history |

Prometheus does **not** provide the Metrics API, so `kubectl top` fails without
metrics-server, and so does any HorizontalPodAutoscaler. kubeadm does not install it.

It lives in `infrastructure/` rather than `observability/` because it is cluster plumbing
for autoscaling, not an observability backend.

```bash
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
helm repo update

helm install metrics-server metrics-server/metrics-server \
  -n kube-system -f infrastructure/metrics-server/values.yaml

kubectl -n kube-system rollout status deploy/metrics-server
kubectl top nodes
kubectl top pods -A
```

> **It will not work without `--kubelet-insecure-tls` on kubeadm.** Kubelet serving
> certificates are self-signed and not signed by the cluster CA, so metrics-server cannot
> verify them and every scrape fails with an x509 error — the pod runs, but `kubectl top`
> reports `metrics not available`.
>
> The flag is in `infrastructure/metrics-server/values.yaml`. The proper fix is
> `serverTLSBootstrap: true` in the kubelet config on every node plus approving the
> resulting CSRs, so kubelets get CA-signed serving certificates. That is node-level work —
> revisit alongside Phase 9, which touches the same files.

**Pass condition:** `kubectl top nodes` prints CPU and memory for all five nodes.

---

## Part 1 — Metrics and dashboards

### 1. Grafana admin credentials

```bash
kubectl create namespace monitoring

kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 24)"

kubectl -n monitoring get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

Save that password. The chart's default is the well-known `prom-operator` — don't leave it.

### 2. Values

`observability/kube-prometheus-stack/values.yaml`:

```yaml
grafana:
  admin:
    existingSecret: grafana-admin
    userKey: admin-user
    passwordKey: admin-password
  ingress:
    enabled: false          # Gateway API only
  persistence:
    enabled: true
    size: 2Gi

prometheus:
  prometheusSpec:
    retention: 7d
    # local-path does NOT enforce PVC size — this is the only thing stopping
    # Prometheus filling the node disk. Keep it below the volume size.
    retentionSize: 8GB
    storageSpec:
      volumeClaimTemplate:
        spec:
          accessModes: [ReadWriteOnce]
          resources:
            requests:
              storage: 10Gi

alertmanager:
  alertmanagerSpec:
    storage:
      volumeClaimTemplate:
        spec:
          accessModes: [ReadWriteOnce]
          resources:
            requests:
              storage: 2Gi
```

> **`retentionSize` is the important line.** `local-path` volumes are plain directories with
> no quota, so a `10Gi` request is advisory. Without `retentionSize`, Prometheus grows until
> the node's disk is full and takes the kubelet with it.

### 3. Install

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update

helm install monitoring prometheus-community/kube-prometheus-stack \
  -n monitoring -f observability/kube-prometheus-stack/values.yaml

kubectl -n monitoring get pods
kubectl -n monitoring get pvc
```

Expect Prometheus and Alertmanager as StatefulSets, Grafana as a Deployment,
node-exporter as a DaemonSet on all five nodes, plus kube-state-metrics and the operator.

### 4. Expose Grafana

`observability/kube-prometheus-stack/httproute.yaml`:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: grafana
  namespace: monitoring
spec:
  parentRefs:
    - name: homelab
      namespace: envoy-gateway-system
  hostnames:
    - "grafana.k8s.vijaiveerapandian.com"
  rules:
    - backendRefs:
        - name: monitoring-grafana
          port: 80
```

```bash
kubectl apply -f observability/kube-prometheus-stack/httproute.yaml
kubectl -n monitoring get svc | grep grafana     # confirm the service name
dig +short grafana.k8s.vijaiveerapandian.com
```

The Service name is chart-release dependent — `monitoring-grafana` for a release named
`monitoring`. Check before assuming.

### 5. Check scrape targets

Grafana → **Explore**, or port-forward Prometheus and open **Status → Targets**.

```bash
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
```

> **Expect three targets down on a kubeadm cluster. This is normal, not a broken install.**
>
> `kube-scheduler`, `kube-controller-manager` and `kube-proxy` bind their metrics ports to
> `127.0.0.1` under kubeadm, so nothing outside the node can scrape them. `kube-etcd` is
> the same — `--listen-metrics-urls=http://127.0.0.1:2381`.
>
> Two options:
> - **Leave them down.** Node, pod, kubelet, API server, CoreDNS and application metrics
>   all work. This is what most homelabs do.
> - **Fix the bind addresses** — set `--bind-address=0.0.0.0` in
>   `/etc/kubernetes/manifests/kube-scheduler.yaml` and `kube-controller-manager.yaml`, one
>   control-plane at a time. Same file-editing discipline Phase 9 needs, so it is decent
>   practice — but it exposes those endpoints on the node network, so pair it with Phase 10's
>   NetworkPolicy work.
>
> Not a blocker either way. Decide later.

### 6. Alerting works

kube-prometheus-stack ships a **`Watchdog`** alert that fires constantly by design — a
dead-man's switch. If you can see it in Alertmanager, the whole path works.

```bash
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093
```

`Watchdog` should be listed as firing. That is the pass condition — no test alert needed.

Routing it somewhere (Slack, email) needs a receiver and a credential, and nothing depends
on it yet. Do it when you want to be paged.

### Checkpoint

Grafana reachable over HTTPS, node and pod dashboards populated, `Watchdog` firing in
Alertmanager, Prometheus retention capped.

---

## Part 2 — Logs (Loki + Alloy)

Loki stores logs; **Grafana Alloy** collects them. Alloy replaces Promtail, which reached
end of life in 2026.

### 1. Loki

`observability/loki/values.yaml` — single binary, filesystem storage, 7-day retention.

```bash
helm repo add grafana https://grafana.github.io/helm-charts
helm repo update

helm install loki grafana/loki -n monitoring -f observability/loki/values.yaml
kubectl -n monitoring get pods,pvc | grep loki
```

Expect **one** `loki-0` pod. The chart defaults to a microservices topology with memcached,
so `read`, `write`, `backend`, both cache tiers, the canary and the gateway are all
explicitly disabled in the values. If extra pods appear, a value did not take.

Two values that are easy to miss:

- **`schemaConfig` is mandatory** — the chart refuses to start without it.
- **`compactor.retention_enabled: true`** — without it `retention_period` is ignored
  entirely and logs grow until the disk fills.

### 2. Alloy

`observability/alloy/values.yaml` — DaemonSet, reads logs via the Kubernetes API.

```bash
helm install alloy grafana/alloy -n monitoring -f observability/alloy/values.yaml
kubectl -n monitoring get pods -l app.kubernetes.io/name=alloy -o wide
```

**Must be five pods, one per node.** The default lands only on the two workers.

> **Control-planes are tainted `NoSchedule`.** Without a toleration the DaemonSet skips
> them, and you silently collect nothing from `kube-apiserver`, `etcd`, `kube-vip` or the
> scheduler. **Phase 9 writes audit logs on the control-planes**, so the collector has to
> be there — the toleration is in the values file.

Health check — `opened log stream` lines are the success signal:

```bash
kubectl -n monitoring logs -l app.kubernetes.io/name=alloy --tail=500 \
  | grep -iE 'level=(error|warn)|forbidden' | head
```

Empty output is a pass.

### 3. Grafana datasource

Loki is a separate Helm release, so the kube-prometheus-stack Grafana does not know about
it. Registered via `grafana.additionalDataSources` in
`observability/kube-prometheus-stack/values.yaml`, then:

```bash
helm upgrade monitoring prometheus-community/kube-prometheus-stack \
  -n monitoring -f observability/kube-prometheus-stack/values.yaml
```

Verify in **Explore → Loki**:

```
{namespace="wallpaper-app"}
```

---

**No log sidecars.** Applications here log to stdout — gunicorn runs with
`--access-logfile - --error-logfile -` — so containerd captures it and Alloy picks it up.
A log sidecar is only needed for an app that writes to files inside its container and
cannot be changed.

> **Reading logs is a privileged capability — flag for Phase 12.** This config uses the
> Kubernetes API rather than a `hostPath` mount of `/var/log`, which avoids a privileged
> volume, but Alloy can still read **every pod's logs on every node**, including anything
> accidentally logged: tokens, secrets in tracebacks. Add `monitoring` to the PSA exemption
> inventory alongside `metallb-system` and `local-path-storage`.

> **Label cardinality.** Only namespace, pod, container and node are promoted to Loki
> labels. Every distinct label combination is a separate stream — adding something
> high-cardinality like a pod UID or request ID will wreck query performance and memory use.

---

## Deferred

- **OpenTelemetry + tracing.** Genuinely useful, but tracing needs an instrumented
  application, which is a project rather than a step.
- **Sidecar exercises.** Instructive, but nothing requires them. If you want the pattern,
  a `postgres-exporter` sidecar on a throwaway pod demonstrates it in minutes without
  taking on a stateful dependency.
- **Datadog.** Duplicates Prometheus and Grafana, needs an account and an API key, and
  ships cluster telemetry off-site. Nothing in the security track depends on it.

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| Prometheus pod `Pending` | PVC — `local-path` binds on first consumer; check `describe` |
| Node disk filling | `retentionSize` unset or above the volume size |
| Grafana 404 through the Gateway | Service name wrong in the HTTPRoute — check `kubectl get svc` |
| `kube-scheduler` / `controller-manager` / `etcd` targets down | Expected on kubeadm — see step 5 |
| Grafana login fails | Wrong key names in `grafana-admin`; must be `admin-user` / `admin-password` |
