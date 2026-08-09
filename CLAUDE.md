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
- **Gateway controller: Envoy Gateway.** Chosen for its `SecurityPolicy` CRDs (JWT/OIDC, rate limiting) and native Envoy metrics/traces, which serve both project goals. Cilium was ruled out — it requires replacing Calico as the CNI.
- **TLS: Let's Encrypt DNS-01 via Cloudflare**, wildcard `*.k8s.vijaiveerapandian.com`. DNS-01 because the cluster is behind NAT and wildcards cannot be issued over HTTP-01.
- **DNS: ExternalDNS** with the Cloudflare provider, `gateway-httproute` source, scoped by `domainFilters` to the `k8s.` subdomain. Records are DNS-only, never proxied.
- **Rancher: dropped.** Needs cluster-admin-equivalent privileges, would force PSA exemptions, and abstracts away the learning this cluster exists for. Rationale recorded at the bottom of `backlog.md`.
- **Karpenter: not applicable.** No bare-metal or Proxmox provider. Cluster API + CAPMOX is the equivalent path, deferred to the optional ops track.

## Layout

Argo CD app-of-apps. Everything except `cluster/` and `docs/` is reconciled from git.

| Path | Contents |
|---|---|
| `bootstrap/` | Argo CD install + the root app-of-apps that points at everything else |
| `infrastructure/` | Platform services — `metallb/`, `envoy-gateway/`, `cert-manager/`, `external-dns/` |
| `observability/` | Prometheus, Grafana, OpenTelemetry, Datadog (Phase 5) |
| `policy/` | Kyverno policies (Phase 11) |
| `apps/` | Actual workloads |
| `cluster/` | **Node-level files, not GitOps-managed** — kubeadm config, `audit-policy.yaml`, `EncryptionConfiguration` (Phase 7). Copied to control-planes by hand; Argo CD cannot reconcile files on a node's filesystem. |
| `docs/` | Runbooks — `kubeadm-bootstrap.md`, `workstation-kubeconfig.md`, `cd-argocd.md` |

One directory per component under `infrastructure/`, each holding the Helm values and any
CRs that component needs (e.g. `metallb/` holds `IPAddressPool` and `L2Advertisement`).

## Conventions

- **Teaching mode.** Explain and hand over commands to run rather than executing against the cluster; the point of this project is learning the mechanics.
- _(Add build/deploy commands and namespace conventions here as they are decided.)_
