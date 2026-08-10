# kubeadm HA Cluster Bootstrap Runbook

Standard `kubeadm` bootstrap for the homelab HA cluster: **3 control-plane + 2 workers**, with a
`kube-vip` virtual IP in front of the API servers and Calico CNI.

## Cluster inventory

| Node      | IP             | Role                         |
|-----------|----------------|------------------------------|
| k8s-cp1   | 192.168.2.73   | control-plane (init node)    |
| k8s-cp2   | 192.168.2.92   | control-plane                |
| k8s-cp3   | 192.168.2.75   | control-plane                |
| k8s-dp1   | 192.168.2.93   | worker (data-plane)          |
| k8s-dp2   | 192.168.2.95   | worker (data-plane)          |

| Setting              | Value                |
|----------------------|----------------------|
| LAN subnet / gateway | `192.168.2.0/24` / `.1` |
| Primary NIC          | `ens18`              |
| Control-plane VIP    | `192.168.2.100` (kube-vip, must be free / outside DHCP) |
| Pod CIDR             | `10.244.0.0/16` (avoids Calico default `192.168.0.0/16`, which collides with the LAN) |
| MetalLB pool (later) | `192.168.2.200-192.168.2.220` |
| Kubernetes version   | `v1.32`              |
| Container runtime    | containerd (`containerd.io` from Docker repo) |

> **Where each stage runs**
> - **Stage 0**: any newly built node, before anything else.
> - **Stages 1–4**: ALL five nodes (identical baseline).
> - **Stages 5–7**: `k8s-cp1` only.
> - **Stage 8**: cp2/cp3 (control-plane join + kube-vip) and dp1/dp2 (worker join).

---

## Stage 0 — new node sanity check (each newly built node)

Run before Stage 1 on any node added to the cluster. kubeadm derives the node name from
the hostname and rejects nodes whose `product_uuid` duplicates an existing one, so
identity has to be right *before* the baseline work.

```bash
hostnamectl                            # Static hostname must match the inventory table
ip -4 addr show ens18                  # correct IP, on the expected NIC
cat /etc/machine-id
sudo cat /sys/class/dmi/id/product_uuid
```

| Check | Why |
|---|---|
| Hostname matches inventory | Becomes the node name in `kubectl get nodes`. |
| IP + NIC as expected | Runbook assumes `ens18`; a different name changes Stage 5 / kube-vip. |
| `machine-id` unique | Duplicates make DHCP reissue one lease to two VMs — looks like random network faults. |
| `product_uuid` unique | kubeadm preflight rejects duplicates outright. |

Fixes:
```bash
sudo hostnamectl set-hostname <node-name>

# only if machine-id was cloned from another node
sudo rm -f /etc/machine-id /var/lib/dbus/machine-id
sudo systemd-machine-id-setup
sudo reboot
```

> A freshly built (non-cloned) VM normally passes all four. The `machine-id` /
> `product_uuid` checks matter when a node is cloned from an existing one.

## Stage 1 — `/etc/hosts` (ALL nodes)

```bash
sudo tee -a /etc/hosts >/dev/null <<'EOF'
# --- k8s cluster nodes ---
192.168.2.73   k8s-cp1
192.168.2.92   k8s-cp2
192.168.2.75   k8s-cp3
192.168.2.93   k8s-dp1
192.168.2.95   k8s-dp2
EOF
```

## Stage 2 — OS prep (ALL nodes)

```bash
# Disable swap
sudo swapoff -a
sudo sed -i.bak '/\sswap\s/s/^/#/' /etc/fstab

# Kernel modules
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
sudo modprobe overlay
sudo modprobe br_netfilter

# sysctl
cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sudo sysctl --system
```

## Stage 3 — containerd runtime (ALL nodes)

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl gpg
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | \
  sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
  https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" | \
  sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt-get update
sudo apt-get install -y containerd.io

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sudo systemctl restart containerd
sudo systemctl enable containerd
```

## Stage 4 — kubeadm / kubelet / kubectl (ALL nodes)

> Use the **literal** version `v1.32` in both lines below. Do NOT rely on a shell
> variable here — an empty variable produces a malformed repo URL
> (`core:/stable://deb`) and a `403 Forbidden` on `apt-get update`.

```bash
sudo apt-get install -y apt-transport-https

curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.32/deb/Release.key | \
  sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.32/deb/ /' | \
  sudo tee /etc/apt/sources.list.d/kubernetes.list

sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl
sudo systemctl enable --now kubelet
```

**Checkpoint (each node):**
```bash
containerd --version
kubeadm version -o short
sudo systemctl is-active containerd kubelet   # kubelet may be "activating" until init — OK
```

---

## Stage 5 — kube-vip static pod (k8s-cp1 ONLY, before init)

Verify the VIP is free first:
```bash
ping -c2 192.168.2.100    # expect 100% packet loss (no reply = free)
```

```bash
export VIP=192.168.2.100
export INTERFACE=ens18
export KVVERSION=v0.8.7

sudo mkdir -p /etc/kubernetes/manifests
sudo ctr image pull ghcr.io/kube-vip/kube-vip:$KVVERSION
sudo ctr run --rm --net-host ghcr.io/kube-vip/kube-vip:$KVVERSION vip \
  /kube-vip manifest pod \
    --interface $INTERFACE \
    --address $VIP \
    --controlplane \
    --arp \
    --leaderElection \
  | sudo tee /etc/kubernetes/manifests/kube-vip.yaml
```

### k8s 1.29+ gotcha (k8s-cp1 only)
On k8s 1.29+, kubeadm creates a reduced-privilege `admin.conf` plus a full-privilege
`super-admin.conf`. kube-vip's leader election needs the privileged one during init, or
init hangs. Point it at `super-admin.conf` for the bootstrap:
```bash
sudo sed -i 's#path: /etc/kubernetes/admin.conf#path: /etc/kubernetes/super-admin.conf#' \
  /etc/kubernetes/manifests/kube-vip.yaml
```
(Optionally revert to `admin.conf` after the cluster is healthy.)

## Stage 6 — `kubeadm init` (k8s-cp1 ONLY)

```bash
sudo kubeadm init \
  --control-plane-endpoint "192.168.2.100:6443" \
  --upload-certs \
  --pod-network-cidr=10.244.0.0/16 \
  --apiserver-advertise-address=192.168.2.73
```

Save the full output — it prints two join commands (control-plane with
`--control-plane --certificate-key`, and worker). The `--certificate-key` expires in **2 hours**.

Set up kubectl on cp1:
```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
```

## Stage 7 — Calico CNI (k8s-cp1 ONLY)

```bash
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.29.1/manifests/tigera-operator.yaml

curl -sO https://raw.githubusercontent.com/projectcalico/calico/v3.29.1/manifests/custom-resources.yaml
sed -i 's#192.168.0.0/16#10.244.0.0/16#' custom-resources.yaml
kubectl create -f custom-resources.yaml
```

**Checkpoint:**
```bash
kubectl get nodes       # k8s-cp1 Ready after Calico is up (~1-2 min)
kubectl get pods -A     # calico-*, coredns, kube-vip, etcd, apiserver Running
```

---

## Stage 8 — join the remaining nodes

### Control-plane join (k8s-cp2 and k8s-cp3)
Run the control-plane join command from the Stage 6 output on each:
```bash
sudo kubeadm join 192.168.2.100:6443 \
  --token <TOKEN> \
  --discovery-token-ca-cert-hash sha256:<HASH> \
  --control-plane \
  --certificate-key <CERT_KEY>
```
Then set up kubectl and add a kube-vip static pod on each (same as Stage 5, but keep
`admin.conf` — the super-admin.conf workaround is only for the first init):
```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config

export VIP=192.168.2.100 INTERFACE=ens18 KVVERSION=v0.8.7
sudo mkdir -p /etc/kubernetes/manifests
sudo ctr image pull ghcr.io/kube-vip/kube-vip:$KVVERSION
sudo ctr run --rm --net-host ghcr.io/kube-vip/kube-vip:$KVVERSION vip \
  /kube-vip manifest pod --interface $INTERFACE --address $VIP --controlplane --arp --leaderElection \
  | sudo tee /etc/kubernetes/manifests/kube-vip.yaml
```

### Worker join (k8s-dp1 and k8s-dp2)
Run the worker join command from the Stage 6 output on each:
```bash
sudo kubeadm join 192.168.2.100:6443 \
  --token <TOKEN> \
  --discovery-token-ca-cert-hash sha256:<HASH>
```

### If the certificate-key / token expired (>2h since init), regenerate on k8s-cp1:
```bash
# fresh worker join command
kubeadm token create --print-join-command

# fresh certificate-key for control-plane joins
sudo kubeadm init phase upload-certs --upload-certs
# then append: --control-plane --certificate-key <new-key>
```

### Post-join: label the workers (on k8s-cp1)
After a worker joins, its `ROLES` column reads `<none>`. That is expected — kubeadm sets
`node-role.kubernetes.io/control-plane=""` on control-planes and deliberately sets nothing
on workers, because "worker" is not a concept Kubernetes has. `kubectl` builds the `ROLES`
column by scanning for labels prefixed `node-role.kubernetes.io/`, so an unlabelled node
prints `<none>`. The node is fully functional either way; the label is cosmetic plus a
scheduling selector.

```bash
kubectl label node k8s-dp1 node-role.kubernetes.io/worker=
kubectl label node k8s-dp2 node-role.kubernetes.io/worker=
```

The trailing `=` sets an empty value, matching what kubeadm does for `control-plane` — the
key carries the meaning, the value is unused. Add `--overwrite` if the label already exists
with a different value.

> **This cannot be done from the node.** The `NodeRestriction` admission plugin (on by
> default under kubeadm) forbids a kubelet from assigning itself any label under the
> `node-role.kubernetes.io/` prefix — otherwise a compromised worker could relabel itself
> as control-plane and attract sensitive workloads. So it will not work via kubelet
> `--node-labels`; it must be applied by an admin against the API after the join.
>
> **It does not survive a rebuild.** The label lives only on the Node object in etcd.
> `kubectl delete node` + re-join and it is gone — hence this step being part of the
> runbook. Harmless while it stays decorative; if anything ever carries a
> `nodeSelector: node-role.kubernetes.io/worker: ""`, a rejoined node silently leaves those
> pods `Pending` with a vague `didn't match node selector` event. Prefer selecting on
> `kubernetes.io/hostname` or a custom label for real scheduling constraints.

**Final checkpoint (on k8s-cp1):**
```bash
kubectl get nodes -o wide     # all 5 nodes Ready; 3 control-plane, 2 workers
kubectl get pods -A
```

`kubectl get nodes` is cluster-scoped — `-A` / `--all-namespaces` does nothing here.
Confirm `ROLES` reads `control-plane` on cp1/cp2/cp3 and `worker` on dp1/dp2.

---

## Phase 2 — manage from the workstation (create the `onprem-k8s` context)

_To be done after all nodes are Ready. Copies `admin.conf` to the laptop, renames the
context to `onprem-k8s`, and points it at the VIP `192.168.2.100:6443`._

## Next phases (tracked separately)

- Phase 3: Argo CD (GitOps, app-of-apps) — manual-first, then migrate.
- Phase 4: MetalLB + Gateway API (controller TBD) + observability
  (kube-prometheus-stack, then OpenTelemetry).
- Phase 6: Argo Rollouts (progressive delivery).
