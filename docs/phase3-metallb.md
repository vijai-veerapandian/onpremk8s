# MetalLB

Bare-metal load balancer. Assigns real LAN IPs to `Service` objects of type
`LoadBalancer` — without it, every such service sits at `<pending>` forever, because
there is no cloud provider to call.

| | |
|---|---|
| Phase | 3 — Networking (step 1) |
| Namespace | `metallb-system` |
| Chart | `metallb/metallb` (https://metallb.github.io/metallb) |
| Manifests | `infrastructure/metallb/pool.yaml` |
| Address pool | `192.168.2.200 – 192.168.2.220` |
| Mode | L2 (ARP) |
| Depends on | Nothing — install first |
| Depended on by | Envoy Gateway (the Gateway's proxy Service needs an address) |

---

## Pre-checks

```bash
# Nothing may answer on the pool range
nmap -sn 192.168.2.200-220

# kube-proxy mode
kubectl get configmap kube-proxy -n kube-system -o yaml | grep -i mode
```

Also confirm in the router that **DHCP does not hand out `.200–.220`**.

Empty output or `mode: ""` means iptables (the kubeadm default) and needs nothing further.
If it reports `ipvs`, set `strictARP: true` in the kube-proxy ConfigMap before installing,
or L2 mode will not work.

## Install

```bash
helm repo add metallb https://metallb.github.io/metallb
helm repo update
helm install metallb metallb/metallb -n metallb-system --create-namespace

kubectl -n metallb-system rollout status deploy/metallb-controller
kubectl apply -f infrastructure/metallb/pool.yaml
```

## Configuration

`infrastructure/metallb/pool.yaml`:

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: homelab-pool
  namespace: metallb-system
spec:
  addresses:
    - 192.168.2.200-192.168.2.220
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: homelab-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - homelab-pool
```

Both objects are required. `IPAddressPool` alone defines addresses but advertises nothing.

## Verify

```bash
kubectl -n metallb-system get pods
kubectl -n metallb-system get ipaddresspool
```

Expected: `metallb-controller` (1), `metallb-speaker` DaemonSet on all 5 nodes, and
`homelab-pool` listing the `.200-.220` range.

The chart also deploys `metallb-frr-k8s` pods (5/5 containers) and a
`frr-k8s-statuscleaner`. These belong to the FRR backend used for BGP mode. They are
harmless in L2 mode — do not remove them.

End-to-end test:

```bash
kubectl create deploy nginx-test --image=nginx
kubectl expose deploy nginx-test --port=80 --type=LoadBalancer
kubectl get svc nginx-test          # EXTERNAL-IP becomes 192.168.2.200
curl http://192.168.2.200
kubectl delete deploy,svc nginx-test
```

---

## Gotchas

**`<pending>` forever.** Almost always means `pool.yaml` was never applied. MetalLB
installs cleanly and does nothing at all until an `IPAddressPool` exists. Check
`kubectl -n metallb-system logs deploy/metallb-controller` — it names the reason.

**Pool overlapping DHCP.** The single most common homelab failure. Two devices end up
with the same address and the symptom is intermittent, random-looking connection
failures rather than an obvious error. The pool must sit outside the router's DHCP range,
same rule as the kube-vip VIP in `phase1-kubeadm-bootstrap.md`.

**L2 mode is failover, not load balancing.** One elected node answers ARP for a given
service IP; all traffic for that IP lands on that node and is kube-proxied onward. Node
failure costs roughly 10 seconds while another takes over. Real traffic distribution
requires BGP mode and a BGP-capable router.

**Privileged workload — note for Phase 12.** The speaker DaemonSet runs with
`hostNetwork` and `NET_RAW`/`NET_ADMIN`. `metallb-system` will need a Pod Security
Admission exemption when `restricted` is enforced.

## Troubleshooting

| Symptom | Cause |
|---|---|
| Service stuck `<pending>` | No `IPAddressPool`, or pool exhausted |
| IP assigned but unreachable | Pool overlaps DHCP, or `strictARP` unset under IPVS |
| Works from some LAN hosts only | ARP cache staleness; test from a fresh host |
| Speaker pods not on all nodes | Node taints — check DaemonSet tolerations |
