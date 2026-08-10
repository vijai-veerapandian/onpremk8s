# Phase 7 — CIS benchmark baseline (kube-bench)

First phase of the security track. **CKS domain: Cluster Setup (~10%).**

kube-bench checks the cluster against the CIS Kubernetes Benchmark and reports PASS / FAIL
/ WARN per control. It changes nothing — it reads config files and process arguments.

| | |
|---|---|
| Tool | `aquasecurity/kube-bench`, run as a Job |
| Manifests | `cluster/kube-bench/` |
| Changes to the cluster | **None** — read-only assessment |
| Feeds | Phases 9, 10, 11 |

> **The deliverable is a triaged list, not a clean score.** A meaningful number of findings
> are expected or not-applicable on kubeadm, and some "remediations" will break a working
> cluster. Deciding *and recording* what to fix and what to accept is the work.

---

## 1. Run it

Two jobs: one on a control-plane, one on a worker. They check different sections.

```bash
mkdir -p cluster/kube-bench
cd ~/Development/repos/personal/onpremk8s

curl -sSL -o cluster/kube-bench/job-master.yaml \
  https://raw.githubusercontent.com/aquasecurity/kube-bench/main/job-master.yaml
curl -sSL -o cluster/kube-bench/job-node.yaml \
  https://raw.githubusercontent.com/aquasecurity/kube-bench/main/job-node.yaml

kubectl apply -f cluster/kube-bench/job-master.yaml
kubectl wait --for=condition=complete job/kube-bench-master --timeout=120s
kubectl logs job/kube-bench-master > /tmp/kube-bench-master.txt

kubectl apply -f cluster/kube-bench/job-node.yaml
kubectl wait --for=condition=complete job/kube-bench-node --timeout=120s
kubectl logs job/kube-bench-node > /tmp/kube-bench-node.txt
```

The master job carries a control-plane nodeSelector and toleration; the node job runs on a
worker. kube-bench detects the Kubernetes version and picks the matching CIS benchmark —
override with `--benchmark cis-1.9` only if detection is wrong.

Clean up when done:

```bash
kubectl delete -f cluster/kube-bench/job-master.yaml -f cluster/kube-bench/job-node.yaml
```

## 2. Read the summary first

```bash
grep -E '^== Summary|checks (PASS|FAIL|WARN|INFO)' /tmp/kube-bench-master.txt
grep -c '^\[FAIL\]' /tmp/kube-bench-master.txt
grep '^\[FAIL\]' /tmp/kube-bench-master.txt
```

Sections:

| Section | Covers | Where |
|---|---|---|
| 1 | Control-plane components and file permissions | master |
| 2 | etcd | master |
| 3 | Control-plane configuration (auth, logging) | master |
| 4 | Worker node — kubelet | node |
| 5 | Policies — RBAC, PSA, NetworkPolicy, secrets | both |

## 3. Triage

For every FAIL and WARN, pick one of four:

| Decision | Meaning |
|---|---|
| **Fix now** | Cheap, safe, no dependency |
| **Fix in Phase N** | Already planned — record which phase |
| **Accept** | Not applicable, or the cure is worse. **Write down why** |
| **Investigate** | Not understood yet |

The accepted-risk list is the real output. A finding you consciously accepted and can
explain is a good answer in an audit or an interview; a finding you never looked at is not.

## 4. What is expected on kubeadm

Do not be alarmed by these — most are by design or already scheduled.

| Finding | Reality |
|---|---|
| `--audit-log-path` not set | **Phase 9.** kubeadm does not enable audit logging |
| `--encryption-provider-config` not set | **Phase 9.** Secrets are unencrypted at rest |
| Section 5 policy checks WARN | Nearly all are *manual* checks describing Phases 10–13 |
| `--protect-kernel-defaults` not `true` | Real, but **the kubelet refuses to start if the node's sysctls do not match**. Fix carefully, one node at a time |
| etcd / apiserver file permissions | Usually PASS on kubeadm; if not, fix — it is cheap |
| `--profiling` still enabled | Low risk on a private cluster, trivial to disable |
| Kubelet `--anonymous-auth` | kubeadm already sets `false` — should PASS |

> **Section 5 is your roadmap.** Those WARNs are not failures to fix today — they are
> literally the contents of Phases 10 (NetworkPolicy), 11 (RBAC), 12 (PSA) and 13 (Kyverno).
> Reading them now tells you what those phases are actually for.

## 5. Decisions — control-plane run, 2026-08-10

Baseline: **39 PASS · 10 FAIL · 11 WARN**.

| ID | Finding | Decision | Why |
|---|---|---|---|
| 1.1.12 | etcd data dir ownership `etcd:etcd` | **Accept** | kubeadm runs etcd as a static pod; there is no `etcd` user on the host. `root:root 0700` is the correct state. The check assumes a package-installed etcd |
| 1.2.5 | `--kubelet-certificate-authority` unset | **Phase 9** | Real. The apiserver cannot verify kubelet serving certificates, so apiserver→kubelet traffic (logs, exec, port-forward) is exposed to MITM from the node network |
| 1.2.15 | apiserver `--profiling` | **Phase 9** | `/debug/pprof` exposed. Low risk on a private cluster, one flag to fix — batch with the audit edits |
| 1.2.16 | `--audit-log-path` unset | **Phase 9** | No audit logging at all. The single largest gap |
| 1.2.17–19 | audit log maxage / maxbackup / maxsize | **Phase 9** | Same edit as 1.2.16 |
| 1.2.30 | `--service-account-extend-token-expiration` | **Phase 11** | Belongs with service-account hardening. Check `serviceaccount_stale_tokens_total` in Prometheus first — non-zero means something still relies on extended legacy tokens |
| 1.3.2 | controller-manager `--profiling` | **Phase 9** | As 1.2.15 |
| 1.4.1 | scheduler `--profiling` | **Phase 9** | As 1.2.15 |

**Two-for-one on 1.2.5.** Kubelet serving certificates are self-signed rather than signed
by the cluster CA. That is the same root cause as metrics-server needing
`--kubelet-insecure-tls`. Fixing it properly — `serverTLSBootstrap: true` in the kubelet
config plus approving the resulting CSRs — closes this finding *and* lets that flag be
removed.

**No control-plane findings were fixed at Phase 7 time.** Every actionable one touches the
static pod manifests, and editing those three times over would be worse than editing them
once in Phase 9.

## 5b. Worker run — fixed immediately

Baseline **17 PASS · 2 FAIL · 6 WARN** → after fix **19 PASS · 0 FAIL · 6 WARN**.

| ID | Finding | Decision |
|---|---|---|
| 4.1.1 | kubelet service file permissions | **Fixed** — `chmod 600` |
| 4.1.9 | `/var/lib/kubelet/config.yaml` permissions | **Fixed** — `chmod 600` |

Both were world-readable at `644`. `config.yaml` exposes the kubelet's entire configuration
to any local user. Only the kubelet and systemd read these, both as root, so restricting
them breaks nothing — no `daemon-reload`, no kubelet restart.

```bash
sudo chmod 600 /usr/lib/systemd/system/kubelet.service.d/10-kubeadm.conf
sudo chmod 600 /var/lib/kubelet/config.yaml
```

**Applied to all five nodes.** The node job only checks one worker, but control-planes run
kubelets with the same files.

> **The drop-in is under `/usr/lib`, not `/etc`.** Newer kubeadm packages moved it. Find it
> with `systemctl cat kubelet | grep '^# /'` rather than assuming a path.
>
> **`/usr/lib` is package-managed**, so a kubelet package upgrade resets these permissions.
> Re-check after any node upgrade — a good argument for the recurring CronJob below.

## 6. Re-run after Phases 9–11

```bash
kubectl apply -f cluster/kube-bench/job-master.yaml
kubectl logs job/kube-bench-master | grep -c '^\[FAIL\]'
```

The FAIL count should drop as audit logging, encryption at rest and RBAC land. That delta
is a concrete measure of the security track's progress.

Worth scheduling as a recurring `CronJob` once the number is stable, so drift shows up.

---

## Gotchas

**Do not blind-remediate.** kube-bench prints a remediation for every finding, and several
will break a running cluster:

- `--protect-kernel-defaults=true` makes the kubelet **refuse to start** unless every
  expected sysctl already matches.
- Tightening permissions on `/etc/kubernetes/*` and `/var/lib/kubelet/*` can stop
  components reading their own config.
- Some section 1 checks assume a non-kubeadm layout and their remediation does not apply.

Apply changes one control-plane at a time, keep a copy of the working manifest, and confirm
the node rejoins before touching the next — the same discipline Phase 9 needs.

**The jobs need host access.** They mount `/etc/kubernetes`, `/var/lib/kubelet` and run with
`hostPID`. That is inherent to inspecting node configuration, and it is why they run as a
one-off Job you delete afterwards rather than something left running. Note it for the
Phase 12 PSA inventory if you later make it a CronJob.

**Version drift.** The benchmark tracks Kubernetes releases. Re-check the mapping after a
cluster upgrade rather than assuming last year's results still apply.
