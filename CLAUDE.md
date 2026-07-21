# onprem-k8s

Homelab on-premises Kubernetes cluster, provisioned with **kubeadm**, managed via **GitOps**, with an **observability/monitoring** stack.

> This is a standalone project. It is **not** related to the EKS / `bootcamp-w2` work in another directory. Keep the two separate.

## Scope

- **Cluster**: bare-metal / homelab Kubernetes, bootstrapped with `kubeadm`.
- **GitOps**: cluster and app state declared as manifests in this repo, reconciled to the cluster.
- **Observability & monitoring**:
  - Prometheus — metrics collection & alerting.
  - Grafana — dashboards & visualization.
  - OpenTelemetry — traces/metrics/logs instrumentation & collection.
  - Datadog — external APM / monitoring integration.

## Layout

_(To be filled in as the repo grows.)_

- `manifests/` — GitOps-managed Kubernetes manifests _(planned)_
- `cluster/` — kubeadm bootstrap config, node setup _(planned)_
- `observability/` — Prometheus, Grafana, OpenTelemetry, Datadog configs _(planned)_

## Conventions

_(Add build/deploy commands, GitOps tooling — e.g. Argo CD / Flux — and namespace conventions here as they are decided.)_
