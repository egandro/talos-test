# Talos test cluster

Scripts for a Talos Kubernetes cluster on the Proxmox test lab.

## Setup

Copy `env.sample` to `.env` and adjust it.

## Workflow

```bash
make iso       # download the Talos ISO into the shared storage
make vms       # create talos-control0/1 and talos-node0/1/2
make cluster   # install Talos, bootstrap Kubernetes, configure MetalLB
make info-vms  # show each VM and its vmbr1 IP
```

`make destroy-vms` removes all `talos-*` VMs unconditionally.
`make destroy-cluster` also removes `cluster/` (Talos secrets and kubeconfig).
`make rebuild` runs `destroy-cluster` followed by `cluster`.
`make cluster` exits early if the cluster is already healthy.

## Network

`vmbr1` is `10.50.0.0/24`. The lab address map is in
`../proxmox-docker-testing/doc/network.md`.

Cluster-specific addresses:

- API VIP: `10.50.0.30`
- MetalLB pool: `10.50.0.222–224`
- Talos node addresses: DHCP `10.50.0.100–199`

The API VIP and MetalLB IPs float on `vmbr1` (`ens19`). Talos's built-in
Flannel CNI is used automatically; no extra CNI install is needed.

### /etc/hosts

Add this on the workstation:

```text
10.50.0.30 talos-api.lab.home.arpa
```

Use `https://10.50.0.30:6443` or `https://talos-api.lab.home.arpa:6443`.
Use the individual node IPs with `talosctl`, not the VIP.

### Kubeconfig

`make cluster` writes `cluster/kubeconfig`:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl get nodes
```

`cluster/` contains Talos/Kubernetes secrets and is gitignored.
