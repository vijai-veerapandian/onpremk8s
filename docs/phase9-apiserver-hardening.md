# Phase 9 — API server hardening

Audit logging, secrets encryption at rest, and the control-plane findings kube-bench
handed over in Phase 7.

**CKS domains: Cluster Hardening (~15%) and Monitoring/Logging (~20%).** The highest-value
phase in the security track — and the only one that can take the cluster down.

| | |
|---|---|
| Files edited | `/etc/kubernetes/manifests/kube-apiserver.yaml` and friends |
| Node-level config | `cluster/` (not GitOps-managed — Argo CD cannot reconcile node files) |
| Blast radius | A typo means that apiserver does not restart |
| Rule | **One control-plane at a time. Confirm it rejoins before touching the next.** |

---

## Part 0 — Safety net

Do not skip this.

```bash
# on k8s-cp1
sudo cp -a /etc/kubernetes/manifests /root/manifests-backup-$(date +%F)
```

Then an etcd snapshot. `etcdctl` lives inside the etcd container:

```bash
kubectl -n kube-system exec -it etcd-k8s-cp1 -- sh -c '
  ETCDCTL_API=3 etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key \
    snapshot save /var/lib/etcd/snapshot-pre-phase8.db'

# copy it off the node
sudo cp /var/lib/etcd/snapshot-pre-phase8.db /root/
```

> **Three control-planes is your real safety margin.** kube-vip keeps the API reachable
> while one apiserver is down. That only holds if you change **one node at a time** — break
> all three and the cluster is unreachable, including the kubectl you would use to fix it.

---

## Part 1 — Audit logging

kubeadm ships with auditing off entirely. Nothing records who did what.

### 1a. Audit policy

The policy decides what gets logged and at what detail. Too broad and you drown in noise
and fill the disk; too narrow and it is useless.

`cluster/audit-policy.yaml` — copy to `/etc/kubernetes/audit-policy.yaml` on each
control-plane:

```yaml
apiVersion: audit.k8s.io/v1
kind: Policy
# Halves the volume — every request would otherwise be logged twice.
omitStages:
  - RequestReceived
rules:
  # Secrets and tokens: Metadata ONLY. Never RequestResponse — that would write
  # secret values in plaintext into the audit log.
  - level: Metadata
    resources:
      - group: ""
        resources: ["secrets", "configmaps"]
      - group: authentication.k8s.io
        resources: ["tokenreviews"]

  # Drop the constant read-only chatter from control-plane components and kubelets.
  - level: None
    users:
      - system:kube-scheduler
      - system:kube-controller-manager
      - system:apiserver
    verbs: ["get", "list", "watch"]
  - level: None
    userGroups: ["system:nodes"]
    verbs: ["get", "list", "watch"]
  - level: None
    nonResourceURLs:
      - /healthz*
      - /readyz*
      - /livez*
      - /metrics
      - /version

  # Everything that changes state, with request bodies.
  - level: Request
    verbs: ["create", "update", "patch", "delete", "deletecollection"]

  # Catch-all.
  - level: Metadata
```

**Rules are evaluated in order and the first match wins** — which is why the secrets rule
is first. Move it below the catch-all and secret contents start appearing in the log.

### 1b. apiserver flags

Edit `/etc/kubernetes/manifests/kube-apiserver.yaml`. Add to `command:`:

```yaml
    - --audit-policy-file=/etc/kubernetes/audit-policy.yaml
    - --audit-log-path=/var/log/kubernetes/audit/audit.log
    - --audit-log-maxage=30
    - --audit-log-maxbackup=10
    - --audit-log-maxsize=100
    - --profiling=false
```

`--profiling=false` closes kube-bench 1.2.15 while the file is open.

**The mounts are the step people forget.** Without them the apiserver crashloops on a
missing file, and the pod is gone so `kubectl logs` cannot help you.

Under `volumeMounts:`:
```yaml
    - mountPath: /etc/kubernetes/audit-policy.yaml
      name: audit-policy
      readOnly: true
    - mountPath: /var/log/kubernetes/audit/
      name: audit-log
      readOnly: false
```

Under `volumes:`:
```yaml
  - name: audit-policy
    hostPath:
      path: /etc/kubernetes/audit-policy.yaml
      type: File
  - name: audit-log
    hostPath:
      path: /var/log/kubernetes/audit/
      type: DirectoryOrCreate
```

Saving the file makes the kubelet restart the apiserver within seconds.

### 1c. Verify — before touching the next node

```bash
# from the workstation
kubectl get nodes
kubectl -n kube-system get pods -l component=kube-apiserver -o wide

# on the node
sudo tail -f /var/log/kubernetes/audit/audit.log
```

You want JSON lines appearing. Then repeat on cp2, then cp3.

**If the apiserver does not come back:** look at the kubelet, not kubectl.

```bash
sudo crictl ps -a | grep apiserver
sudo crictl logs <container-id>
sudo journalctl -u kubelet -n 50
```

Restore from the backup taken in Part 0 and the pod restarts within seconds.

### 1d. controller-manager and scheduler profiling

Lower risk — smaller files, and the cluster tolerates them being down briefly.

Add `- --profiling=false` to `command:` in both
`/etc/kubernetes/manifests/kube-controller-manager.yaml` and `kube-scheduler.yaml`, on each
control-plane. Closes kube-bench 1.3.2 and 1.4.1.

---

## Part 2 — Encryption at rest

Secrets are currently base64 in etcd — that is encoding, not encryption. Anyone with the
etcd data files or a snapshot can read every secret in the cluster.

### 2a. Generate one key

```bash
head -c 32 /dev/urandom | base64
```

> **Generate it once and use the same value on all three control-planes.** A secret written
> via cp1 cannot be decrypted by cp2 with a different key. This is the mistake that turns
> into intermittent, baffling failures.

### 2b. Config file

`/etc/kubernetes/enc/encryption-config.yaml`, mode `0600`, on each control-plane:

```yaml
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources:
      - secrets
    providers:
      - aescbc:
          keys:
            - name: key1
              secret: <THE BASE64 KEY>
      # identity must be LAST. It is what lets the apiserver still read the
      # secrets that were written before encryption was enabled.
      - identity: {}
```

> **This file is not in git and must not be.** It is the key to every secret in the cluster,
> and it is not in the etcd snapshot either. Back it up separately — lose it and every
> encrypted secret is unrecoverable.

### 2c. apiserver flag

```yaml
    - --encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml
    - --encryption-provider-config-automatic-reload=true
```

Mount it:
```yaml
    - mountPath: /etc/kubernetes/enc
      name: enc
      readOnly: true
```
```yaml
  - name: enc
    hostPath:
      path: /etc/kubernetes/enc
      type: DirectoryOrCreate
```

One node at a time, same as Part 1.

### 2d. Rewrite existing secrets

Encryption applies on write. Existing secrets stay plaintext until rewritten:

```bash
kubectl get secrets -A -o json | kubectl replace -f -
```

### 2e. Prove it

```bash
kubectl -n kube-system exec -it etcd-k8s-cp1 -- sh -c '
  ETCDCTL_API=3 etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key \
    get /registry/secrets/wallpaper-app/wallpaper-app-secret' | hexdump -C | head

```

Look for `k8s:enc:aescbc:v1:key1` at the start of the value. Seeing the secret in cleartext
means it was not rewritten.

---

## Part 3 — Audit logs into Loki

The log lives on the node's filesystem, so Alloy's Kubernetes-API source cannot see it —
it is not container stdout. It needs a file source with a hostPath mount on the
control-planes.

Add to `observability/alloy/values.yaml`: a `local.file_match` for
`/var/log/kubernetes/audit/*.log`, a `loki.source.file`, and a hostPath mount. Alloy
already tolerates the control-plane taint from Phase 6.

Then in Grafana: `{job="audit"}`.

> **This is why the control-plane disks were extended.** Audit logging writes continuously,
> and `--audit-log-maxsize=100` × `--audit-log-maxbackup=10` is up to 1 GB per node before
> rotation reclaims anything.

---

## Part 4 — Make it survive an upgrade

**`kubeadm upgrade apply` regenerates the static pod manifests.** Every flag added by hand
in Parts 1–3 — audit logging, encryption at rest, `--profiling=false` — can be lost at the
next Kubernetes upgrade, silently.

Hand-editing is the right way to *learn* it, and it is the CKS skill. But once it works,
persist it so kubeadm regenerates the manifests **with** your settings:

```bash
kubectl -n kube-system get cm kubeadm-config -o yaml > /tmp/kubeadm-config.yaml
```

Add the flags under `apiServer.extraArgs`, and the policy/key mounts under
`apiServer.extraVolumes`, in the `ClusterConfiguration`. Same for
`controllerManager.extraArgs` and `scheduler.extraArgs` for `--profiling`.

- [ ] Flags moved into `kubeadm-config`
- [ ] Verify with `kubeadm upgrade plan` — it renders what the manifests would become
- [ ] Keep a copy at `cluster/kubeadm-config.yaml` (node-level config, not GitOps-managed)

> Discovering that audit logging vanished during an upgrade is the kind of failure you find
> months later, while looking for the logs of something that already happened.

---

## Deferred

**`--kubelet-certificate-authority` (kube-bench 1.2.5).** The apiserver cannot verify
kubelet serving certificates because kubeadm issues them self-signed. The proper fix is
`serverTLSBootstrap: true` in the kubelet config on every node, approving the resulting
CSRs, then setting the flag. Worth doing — it also removes metrics-server's
`--kubelet-insecure-tls` — but it touches all five nodes and is a separate piece of work.

**`--service-account-extend-token-expiration=false` (1.2.30).** Assigned to Phase 11.
Check `serviceaccount_stale_tokens_total` in Prometheus first.

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| apiserver crashloops after edit | Missing `hostPath` mount for the policy or key file — `crictl logs` |
| `kubectl` hangs after edit | You changed more than one control-plane. Restore from backup |
| Audit log empty | Policy dropped everything, or the log path is not mounted writable |
| Secret unreadable from one node | Encryption keys differ between control-planes |
| `identity` first in providers | Nothing gets encrypted — it matches everything |
| Node disk filling | `maxsize` × `maxbackup` per node; lower them or ship and rotate faster |
