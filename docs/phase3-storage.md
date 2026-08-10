# Storage — local-path-provisioner

Provides a default `StorageClass` so `PersistentVolumeClaim`s can bind. Platform
foundation, alongside networking.

| | |
|---|---|
| Phase | 3 — Platform foundation |
| Namespace | `local-path-storage` |
| Manifests | `infrastructure/local-path/` |
| StorageClass | `local-path` (default) |
| Depends on | Nothing |
| Depended on by | wallpaper-app (Phase 5), Prometheus (Phase 6) |

---

## Why this is needed

kubeadm ships **no storage provisioner**. On a cloud distribution the provider supplies
one; on bare metal there is nothing, so every `PersistentVolumeClaim` stays `Pending`
forever with `no persistent volumes available for this claim`.

```bash
kubectl get storageclass        # expect: No resources found
```

Nothing in the Phase 3 networking stack needs storage — all four components are stateless.
This exists for Phase 5 onward — wallpaper-app keeps its schedule on a PVC.

## Install

Pinned to **v0.0.37** (released 2026-08-05). **Never use a `master` URL** — it is a moving
target that installs something different on a rebuild. Check
`github.com/rancher/local-path-provisioner/releases` when deliberately upgrading.

> `rancher/local-path-provisioner` is **not Rancher**. It is a standalone provisioner —
> one Deployment, one StorageClass, one ConfigMap — authored by Rancher Labs and shipped as
> the default storage in k3s. Rancher Manager, the multi-cluster platform, remains dropped
> (see `backlog.md`). Same company, unrelated software.

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml

kubectl -n local-path-storage get pods
kubectl get storageclass
```

Save the manifest into `infrastructure/local-path/` for reproducibility:

```bash
curl -sSL -o infrastructure/local-path/local-path-storage.yaml \
  https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
```

## Make it the default

```bash
kubectl patch storageclass local-path \
  -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'

kubectl get storageclass        # local-path (default)
```

Without the default annotation, every PVC must name `storageClassName: local-path`
explicitly. Charts that omit it — most of them — will produce a `Pending` claim.

## Verify

Do it now, before anything depends on it. A PVC alone is not proof — see the binding-mode
gotcha below.

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: storage-test
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 128Mi
---
apiVersion: v1
kind: Pod
metadata:
  name: storage-test
spec:
  containers:
    - name: test
      image: busybox
      command: ["sh", "-c", "echo ok > /data/test && sleep 3600"]
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: storage-test
EOF
```

```bash
kubectl get pvc storage-test          # Bound, only after the pod schedules
kubectl exec storage-test -- cat /data/test    # ok
```

Clean up:
```bash
kubectl delete pod storage-test
kubectl delete pvc storage-test
```

---

## Gotchas

**`Pending` until a pod consumes it — this is correct.** The StorageClass uses
`volumeBindingMode: WaitForFirstConsumer`, so the PV is only created once a pod is
scheduled and the provisioner knows which node to put the directory on. A PVC sitting
`Pending` with no pod is normal, not a fault. Check with:

```bash
kubectl get storageclass local-path -o jsonpath='{.volumeBindingMode}{"\n"}'
```

**Requested size is not enforced.** Volumes are directories under
`/opt/local-path-provisioner` on the node — there is no quota. A PVC asking for `2Gi` can
grow until the node's disk fills, taking the kubelet down with it. Prometheus retention in
Phase 6 is the realistic risk here; set retention limits in the application, not the PVC.

**Data is pinned to one node.** The volume is a directory on whichever node the pod first
landed on. If that node is unavailable the pod cannot reschedule elsewhere — it stays
`Pending` with the volume node affinity unsatisfiable. There is no replication.

**Node loss means data loss.** No replication, no snapshots. wallpaper-app's saved
schedule and Prometheus's TSDB both live here. Back up anything that matters at the
application level.

**Default reclaim policy is `Delete`.** Deleting a PVC deletes the directory and its
contents immediately. For anything you care about, set the PV's reclaim policy to `Retain`
or take application-level backups.

**Privileged helper pods — note for Phase 11.** The provisioner creates short-lived helper
pods that mount `hostPath` to create and remove directories. `local-path-storage` will need
a Pod Security Admission exemption when `restricted` is enforced. Add it to the inventory
alongside `metallb-system`.

## When to replace it

local-path is the right call for a homelab starting out: one manifest, no dependencies,
easy to reason about. Move to **Longhorn** when any of these become true:

- You want a stateful workload to survive a node failure.
- You want volume snapshots or scheduled backups.
- Prometheus retention grows past what one node's disk should hold.

Longhorn replicates across nodes and provides snapshots, at the cost of running a
distributed storage system on the cluster it stores data for.

## Troubleshooting

| Symptom | Cause |
|---|---|
| PVC `Pending`, no pod attached | Normal — `WaitForFirstConsumer` |
| PVC `Pending` with a pod attached | No default StorageClass, or the provisioner pod is down |
| `no persistent volumes available for this claim` | No StorageClass at all |
| Pod `Pending`, volume node affinity conflict | The PV is bound to a node that cannot take the pod |
| Node disk full | A PVC outgrew its request — sizes are not enforced |
