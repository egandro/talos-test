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
make cert-manager  # install cert-manager with the step-ca ACME issuer
make nginx         # install ingress-nginx + a demo site with a step-ca cert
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

### DNS

The lab dnsmasq serves static records from
`../proxmox-docker-testing/dnsmasq/hosts.d/` and reloads them live via
`--hostsdir`. Add the cluster names to that directory, for example in
`extra.hosts`:

```text
10.50.0.30  talos-api.lab.home.arpa
10.50.0.222 nginx.lab.home.arpa
10.50.0.16  ca.lab.home.arpa
```

For workstation access, add the same lines to `/etc/hosts` (or point the
workstation at the lab DNS `10.50.0.10`).

Use `https://10.50.0.30:6443` or `https://talos-api.lab.home.arpa:6443`.
Use the individual node IPs with `talosctl`, not the VIP.

## TLS

`make cert-manager` installs cert-manager and creates the `step-ca-acme`
ClusterIssuer. It also adds the `acme` provisioner to step-ca if it is missing
(using `STEPCA_PASSWORD` from `.env`) and forwards `lab.home.arpa` DNS lookups
to the lab dnsmasq.

`make nginx` installs ingress-nginx with its LoadBalancer pinned to
`10.50.0.222` and deploys a demo nginx at `https://nginx.lab.home.arpa` with a
certificate from step-ca (`nginx-demo-tls`).

### Kubeconfig

`make cluster` writes `cluster/kubeconfig`:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl get nodes
```

`cluster/` contains Talos/Kubernetes secrets and is gitignored.
