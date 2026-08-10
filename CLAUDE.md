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

- **Gateway API only — no Ingress controller.** Every chart installs with its Ingress disabled and is fronted by a hand-written `HTTPRoute`. cert-manager needs `config.gatewayAPI.enabled=true` (the old `ExperimentalGatewayAPISupport` gate was removed in 1.15 and is silently ignored).
- **Gateway controller: Envoy Gateway.** Chosen for its `SecurityPolicy` CRDs (JWT/OIDC, rate limiting) and native Envoy metrics/traces, which serve both project goals. Cilium was ruled out — it requires replacing Calico as the CNI.
- **TLS: Let's Encrypt DNS-01 via Cloudflare**, wildcard `*.k8s.vijaiveerapandian.com`. DNS-01 because the cluster is behind NAT and wildcards cannot be issued over HTTP-01.
- **DNS: ExternalDNS** with the Cloudflare provider, `gateway-httproute` source. `domainFilters` must name the **zone** (`vijaiveerapandian.com`) — a subdomain filter excludes the zone itself and silently skips every record. `policy=upsert-only` is the real safety rail. Records are DNS-only, never proxied.
- **Rancher: dropped.** Needs cluster-admin-equivalent privileges, would force PSA exemptions, and abstracts away the learning this cluster exists for. Rationale recorded at the bottom of `backlog.md`.
- **Karpenter: not applicable.** No bare-metal or Proxmox provider. Cluster API + CAPMOX is the equivalent path, deferred to the optional ops track.
- **Secrets: created by hand, never committed.** Vault + External Secrets Operator was considered and dropped — not on the CKS curriculum, and disproportionate machinery for four secrets, including manual unsealing after every reboot. Phase 8's encryption at rest is the real control. Sealed Secrets if committing secrets to git ever becomes a genuine need.
- **Argo CD manages new apps only.** The Phase 3 stack (MetalLB, Envoy Gateway, cert-manager, ExternalDNS) stays hand-managed and documented — adoption carries prune risk on the Gateway for little marginal learning.
- **Storage: `local-path-provisioner`** as the default StorageClass. Node-bound and unreplicated; adequate for a homelab, revisit if Phase 6 retention grows.

## Layout

Argo CD app-of-apps. Everything except `cluster/` and `docs/` is reconciled from git.

| Path | Contents |
|---|---|
| `bootstrap/` | Argo CD install + the root app-of-apps that points at everything else |
| `infrastructure/` | Platform services — `metallb/`, `envoy-gateway/`, `cert-manager/`, `external-dns/` |
| `observability/` | Prometheus, Grafana, OpenTelemetry, Datadog (Phase 6) |
| `policy/` | Kyverno policies (Phase 12) |
| `apps/` | Actual workloads |
| `cluster/` | **Node-level files, not GitOps-managed** — kubeadm config, `audit-policy.yaml`, `EncryptionConfiguration` (Phase 8). Copied to control-planes by hand; Argo CD cannot reconcile files on a node's filesystem. |
| `docs/` | Runbooks, named `phase<N>-<topic>.md`. A `phase<N>-<name>.md` orchestration doc per phase (order, smoke test, cleanup) plus one per component |

One directory per component under `infrastructure/`, each holding the Helm values and any
CRs that component needs (e.g. `metallb/` holds `IPAddressPool` and `L2Advertisement`).

## Conventions

- **Teaching mode.** Explain and hand over commands to run rather than executing against the cluster; the point of this project is learning the mechanics.
- _(Add build/deploy commands and namespace conventions here as they are decided.)_
