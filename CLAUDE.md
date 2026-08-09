# onprem-k8s

Homelab on-premises Kubernetes cluster, provisioned with **kubeadm**, managed via **GitOps**, built as a **DevSecOps / CKS-equivalent** cluster with a full **observability** stack.

> This is a standalone project. It is **not** related to the EKS / `bootcamp-w2` work in another directory. Keep the two separate.

## Goals

Two co-equal goals. `backlog.md` is the authoritative phased plan — check it before proposing work.

1. **DevSecOps / CKS-equivalent cluster.** Phases are sequenced onto the CKS domains: CIS benchmarking, API server audit logging, secrets encryption at rest, default-deny NetworkPolicy, least-privilege RBAC, Pod Security Admission, Kyverno policy-as-code, supply-chain (Trivy + cosign), AppArmor/seccomp, and Falco runtime detection.
2. **Full observability stack.** Prometheus, Grafana, OpenTelemetry, Datadog — a deliverable in its own right, and the destination for everything the security track emits.

## Scope

- **Cluster**: homelab Kubernetes on Proxmox VMs, bootstrapped with `kubeadm`. 3 control-plane + 2 workers, HA via kube-vip, Calico CNI, v1.32.
- **GitOps**: cluster and app state declared as manifests in this repo, reconciled by Argo CD.
- **Observability**:
  - Prometheus — metrics collection & alerting.
  - Grafana — dashboards & visualization.
  - OpenTelemetry — traces/metrics/logs instrumentation & collection.
  - Datadog — external APM / monitoring integration.
- **Security**: see goal 1 above and the security track in `backlog.md`.

## Decisions

Settled; don't reopen without saying why.

- **Gateway API only — no Ingress controller.** Every chart installs with its Ingress disabled and is fronted by a hand-written `HTTPRoute`. cert-manager needs `ExperimentalGatewayAPISupport` for Gateway certs.
- **Rancher: dropped.** Needs cluster-admin-equivalent privileges, would force PSA exemptions, and abstracts away the learning this cluster exists for. Rationale recorded at the bottom of `backlog.md`.
- **Karpenter: not applicable.** No bare-metal or Proxmox provider. Cluster API + CAPMOX is the equivalent path, deferred to the optional ops track.

## Layout

_(To be filled in as the repo grows.)_

- `manifests/` — GitOps-managed Kubernetes manifests _(planned)_
- `cluster/` — kubeadm bootstrap config, node setup _(planned)_
- `observability/` — Prometheus, Grafana, OpenTelemetry, Datadog configs _(planned)_
- `policy/` — Kyverno policies, reconciled by Argo CD _(planned)_
- `docs/` — runbooks (`kubeadm-bootstrap.md`, `cd-argocd.md`)

## Conventions

- **Teaching mode.** Explain and hand over commands to run rather than executing against the cluster; the point of this project is learning the mechanics.
- _(Add build/deploy commands and namespace conventions here as they are decided.)_
