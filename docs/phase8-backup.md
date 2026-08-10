# Phase 8 — Backup and restore

Two backups covering two different failures. Done **before** Phase 9, because that phase
edits `kube-apiserver.yaml` on live control-planes.

| | Covers | Restores |
|---|---|---|
| **etcd snapshot** | Whole cluster state | A broken or corrupted control plane |
| **Velero → S3** | Namespaces, workloads, PV data | A deleted app; migration to a new cluster |

**Not a CKS phase** — etcd backup/restore is CKA territory and Velero is on neither exam.
It is here because an untested backup and a risky change are a bad combination.

> **The two are not interchangeable.** Velero runs *inside* the cluster and needs a working
> API server. Phase 9's failure mode is the API server not starting, so Velero cannot help
> there. That is what the etcd snapshot and the manifest copy are for.

---

## Part 1 — etcd snapshots

### 1a. Manual snapshot

`etcdctl` lives inside the etcd static pod, so there is nothing to install:

```bash
kubectl -n kube-system exec -it etcd-k8s-cp1 -- sh -c '
  ETCDCTL_API=3 etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key \
    snapshot save /var/lib/etcd/snapshot-$(date +%F-%H%M).db'
```

### 1b. Scheduled, via systemd

`cluster/etcd-backup/etcd-snapshot.sh` on each control-plane, at `/usr/local/bin/`:

```bash
#!/usr/bin/env bash
set -euo pipefail

SNAP_DIR=/var/backups/etcd
KEEP=7
STAMP=$(date +%F-%H%M)

mkdir -p "$SNAP_DIR"

ETCDCTL_API=3 /usr/local/bin/etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save "$SNAP_DIR/etcd-$STAMP.db"

# keep the newest $KEEP
ls -1t "$SNAP_DIR"/etcd-*.db | tail -n +$((KEEP + 1)) | xargs -r rm --

# off-node copy — a snapshot on the node it protects is not a backup
aws s3 cp "$SNAP_DIR/etcd-$STAMP.db" "s3://$BUCKET/etcd/$(hostname)/" --only-show-errors
```

> **A systemd timer, not a Kubernetes CronJob.** The point of an etcd backup is to survive
> the cluster being broken. A CronJob needs a working scheduler and API server — exactly
> what you have lost when you need the snapshot most.

`/etc/systemd/system/etcd-snapshot.service` and `.timer`, daily:

```ini
# etcd-snapshot.timer
[Timer]
OnCalendar=daily
Persistent=true
```

```bash
sudo systemctl enable --now etcd-snapshot.timer
sudo systemctl list-timers etcd-snapshot.timer
```

> **Snapshots contain every Secret in the cluster**, and Phase 9's encryption at rest does
> not change that — the snapshot holds the same encrypted blobs, and the decryption key sits
> on the same control-planes. Treat a snapshot as equivalent to full cluster access:
> `chmod 600`, restricted S3 bucket, encryption on the bucket.

### 1c. Practise the restore

**An untested backup is not a backup.** Restoring etcd is disruptive, so do it deliberately
rather than for the first time in an outage. The shape:

```bash
sudo systemctl stop kubelet
sudo etcdutl snapshot restore /var/backups/etcd/etcd-<stamp>.db \
  --data-dir /var/lib/etcd-restored
# point the etcd static pod's hostPath at the restored dir, then
sudo systemctl start kubelet
```

On a 3-node HA cluster a genuine restore means restoring on all three and re-forming the
cluster. Worth reading through before you need it.

---

## Part 2 — Velero with AWS S3

### 2a. Bucket and IAM

Create an S3 bucket (versioning on, default encryption on, all public access blocked) and
an IAM user with access to only that bucket:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject", "s3:PutObject", "s3:DeleteObject",
        "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::YOUR-BUCKET/*"
    },
    {
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::YOUR-BUCKET"
    }
  ]
}
```

No EC2 or EBS permissions — there are no cloud volumes to snapshot.

> **On-prem means static access keys.** There is no IRSA or instance profile here, so an
> access key ends up in the cluster as a Secret. Scope it to this one bucket, and rotate it
> on a schedule you actually keep.

### 2b. Install

```bash
curl -sSL -o /tmp/velero.tar.gz \
  https://github.com/vmware-tanzu/velero/releases/latest/download/velero-linux-amd64.tar.gz
tar -xzf /tmp/velero.tar.gz -C /tmp
sudo install -m 555 /tmp/velero-*/velero /usr/local/bin/velero
```

```bash
cat > /tmp/credentials-velero <<'EOF'
[default]
aws_access_key_id=YOUR_KEY
aws_secret_access_key=YOUR_SECRET
EOF

velero install \
  --provider aws \
  --plugins velero/velero-plugin-for-aws:v1.10.0 \
  --bucket YOUR-BUCKET \
  --backup-location-config region=YOUR-REGION \
  --secret-file /tmp/credentials-velero \
  --use-node-agent \
  --default-volumes-to-fs-backup \
  --use-volume-snapshots=false

shred -u /tmp/credentials-velero
```

Two flags carry the weight:

- **`--use-volume-snapshots=false`** — `local-path` has no CSI driver and no
  `VolumeSnapshotClass`, so there is nothing to snapshot.
- **`--use-node-agent --default-volumes-to-fs-backup`** — file-system backup (kopia) copies
  PV contents instead. Without these, Velero backs up the PVC *object* and none of its data.

```bash
velero backup-location get      # must show Available
kubectl -n velero get pods      # velero + a node-agent per node
```

### 2c. First backup and a real restore test

```bash
velero backup create wallpaper-test --include-namespaces wallpaper-app --wait
velero backup describe wallpaper-test --details
```

Then actually destroy and restore it — this is the part that matters:

```bash
kubectl delete namespace wallpaper-app
velero restore create --from-backup wallpaper-test --wait

kubectl -n wallpaper-app get pods,pvc
curl -s https://wallpaper.k8s.vijaiveerapandian.com/health
```

> **Argo CD will fight the restore.** `wallpaper-app` has `selfHeal` and `prune` enabled, so
> Argo CD may recreate or re-prune resources mid-restore. Disable auto-sync on that
> Application before testing, and re-enable afterwards.

### 2d. Schedule it

```bash
velero schedule create daily-all \
  --schedule="0 2 * * *" \
  --ttl 168h \
  --exclude-namespaces kube-system,velero
```

---

## What is actually worth backing up here

Be honest about the value, because it changes what you protect:

| Data | Covered by | Worth restoring? |
|---|---|---|
| Workload manifests | **git** — Argo CD recreates them | git is the backup |
| The four hand-made Secrets | Nothing | **The real gap.** Sealed Secrets would put them in git |
| wallpaper-app schedule (PVC) | Velero FS backup | Trivial, but proves the mechanism |
| Prometheus TSDB, Loki logs | Velero FS backup | Disposable — exclude them, they are large and low value |
| Cluster certs, static pod manifests | **etcd snapshot + `/root/manifests-backup-*`** | Yes |

GitOps already covers most of what Velero would. The genuine gaps are the secrets and the
control-plane configuration — which is why both backups exist rather than just one.

---

## Troubleshooting

| Symptom | Cause |
|---|---|
| `backup-location` `Unavailable` | IAM policy, wrong region, or bucket name typo |
| Backup completes, PV data missing | `--default-volumes-to-fs-backup` not set, or node-agent not running |
| Restore leaves pods `Pending` | PVC restored but `local-path` binds to a node — check volume node affinity |
| Restored resources vanish | Argo CD `prune` — disable auto-sync during the test |
| `etcdctl: not found` on the host | It lives in the etcd container; `kubectl exec` or install `etcd-client` |
| Snapshot restore fails on HA | A real restore is all three control-planes, not one |
