# Workstation kubeconfig runbook

Copies the cluster-admin kubeconfig from `k8s-cp1` to the workstation as an `onprem-k8s`
context, **merged into `~/.kube/config` without disturbing existing contexts**.

Completed 2026-08-09 (Phase 2).

| Item | Value |
|---|---|
| Source | `k8s-cp1` (`192.168.2.73`) `:/etc/kubernetes/admin.conf` |
| API endpoint | `192.168.2.100:6443` (kube-vip VIP — **not** a node IP) |
| Context name | `onprem-k8s` |
| Cluster / user names | `onprem-k8s` / `onprem-k8s-admin` |
| Standalone copy | `~/.kube/onprem-k8s.conf` |

> **The whole runbook is shaped around one risk:** this workstation holds unrelated
> contexts (EKS work in another directory). The classic destructive move is
> `scp cp1:/etc/kubernetes/admin.conf ~/.kube/config`, which silently discards all of
> them. Every step below keeps the new config in its own file until a merge is verified.

---

## Step 0 — Pre-flight (workstation)

```bash
kubectl version --client
ls -la ~/.kube/
kubectl config get-contexts        # note what already exists — it must survive
echo "${KUBECONFIG:-<unset>}"
```

Confirm the VIP is reachable:
```bash
curl -k https://192.168.2.100:6443/version
```

`401 Unauthorized` is **success** — TLS terminated and the API server replied, there are
just no credentials yet. Connection refused or a timeout is a routing / kube-vip problem;
fix that before continuing.

## Step 1 — Back up the existing kubeconfig

```bash
cp ~/.kube/config ~/.kube/config.bak.$(date +%F-%H%M)
```

Skip only if Step 0 showed no `~/.kube/config`.

## Step 2 — Copy `admin.conf` off cp1

On **k8s-cp1**:
```bash
sudo cp /etc/kubernetes/admin.conf /tmp/admin.conf
sudo chown $USER /tmp/admin.conf
```

On the **workstation**:
```bash
scp vijai@192.168.2.73:/tmp/admin.conf ~/.kube/onprem-k8s.conf
chmod 600 ~/.kube/onprem-k8s.conf
```

Back on **cp1** — it is a cluster-admin credential sitting readable in `/tmp`:
```bash
rm /tmp/admin.conf
```

> The `/tmp` hop exists because `admin.conf` is root-owned `0600`, so a direct `scp` as a
> normal user gets permission denied. The tempting one-liner
> `ssh cp1 'sudo cat ...' > file` fails with `sudo: no tty present`, and `ssh -t` injects
> carriage returns that corrupt the YAML.

## Step 3 — Verify the server URL is the VIP

```bash
grep server: ~/.kube/onprem-k8s.conf     # expect https://192.168.2.100:6443
```

This is a check, not a change — `kubeadm init` was run with
`--control-plane-endpoint 192.168.2.100:6443`, so the VIP is already baked in.

> If this shows a node IP such as `192.168.2.73`, kubectl would talk only to cp1 and lose
> API access whenever cp1 is down — exactly the failure kube-vip exists to prevent. Fix
> the endpoint rather than working around it.

## Step 4 — Rename the generic identifiers

kubeadm names everything `kubernetes` / `kubernetes-admin`, which invites collisions in a
shared config.

```bash
sed -i \
  -e 's/kubernetes-admin@kubernetes/onprem-k8s/g' \
  -e 's/kubernetes-admin/onprem-k8s-admin/g' \
  -e 's/^  name: kubernetes$/  name: onprem-k8s/' \
  -e 's/^    cluster: kubernetes$/    cluster: onprem-k8s/' \
  ~/.kube/onprem-k8s.conf
```

Order matters — the longest string is replaced first, or `kubernetes-admin` partially
rewrites the context name. Verify:

```bash
grep -E 'name:|cluster:|user:|current-context:' ~/.kube/onprem-k8s.conf
```

Expect `onprem-k8s` and `onprem-k8s-admin`, with no bare `kubernetes` remaining.

## Step 5 — Test standalone, before merging

```bash
KUBECONFIG=~/.kube/onprem-k8s.conf kubectl get nodes -o wide
```

All 5 nodes `Ready`; `worker` in ROLES for dp1/dp2. Fix any failure here — merging a
broken config only makes it harder to diagnose.

## Step 6 — Merge

```bash
KUBECONFIG=~/.kube/config:~/.kube/onprem-k8s.conf kubectl config view --flatten > ~/.kube/merged.tmp
kubectl config get-contexts --kubeconfig ~/.kube/merged.tmp
```

Confirm the pre-existing contexts **and** `onprem-k8s` are all present. Only then:

```bash
mv ~/.kube/merged.tmp ~/.kube/config
chmod 600 ~/.kube/config
```

> **Never redirect straight into `~/.kube/config` when it is also an input.** The shell
> truncates the file before `kubectl` reads it, so an empty config overwrites the real
> one and every context is lost. Hence the `.tmp` file and the Step 1 backup.

`--flatten` inlines the certificate data, making the merged config self-contained.

## Step 7 — Switch and verify

```bash
kubectl config use-context onprem-k8s
kubectl get nodes -o wide
kubectl config get-contexts
```

---

## Security note — this is a cluster-admin credential

`admin.conf` grants full cluster-admin, and **Kubernetes has no certificate revocation**.
The client certificate stays valid until it expires (~1 year) or the cluster CA is
rotated. It cannot be turned off if the laptop is lost.

Acceptable for a homelab today; Phase 10 (RBAC) replaces it with a scoped day-to-day user
and keeps `admin.conf` as break-glass only.

On v1.29+ kubeadm already separates these: `admin.conf` is bound to the
`kubeadm:cluster-admins` group via RBAC, while `super-admin.conf` on cp1 carries the
`system:masters` bypass. Treat `super-admin.conf` as the credential that never leaves the
control-plane node.

## Certificate expiry

Check from cp1:
```bash
sudo kubeadm certs check-expiration
```

When `admin.conf` approaches expiry, regenerate on cp1 and repeat Steps 2–6:
```bash
sudo kubeadm certs renew admin.conf
```

## Troubleshooting

| Symptom | Cause |
|---|---|
| `couldn't get current server API group list ... connection refused` | VIP not answering — check kube-vip static pods on the control-planes |
| `x509: certificate signed by unknown authority` | CA data lost or mangled in the merge — restore the backup and redo Step 6 |
| `error: You must be logged in to the server (Unauthorized)` | Client cert expired — see *Certificate expiry* above |
| Existing contexts vanished | Redirected into `~/.kube/config` while reading it — restore `~/.kube/config.bak.*` |
| `Unable to connect ... i/o timeout` | Workstation cannot route to `192.168.2.0/24`, or a host firewall is blocking 6443 |
