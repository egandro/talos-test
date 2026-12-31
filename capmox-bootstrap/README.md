# CAPMOX bootstrap

Creates a Talos Kubernetes cluster on Proxmox with Cluster API + CAPMOX, using a
temporary `kind` bootstrap cluster, then pivots management into the Talos cluster
and removes the kind cluster.

## Layout

- `env.example` — defaults and pinned tool/provider versions; override in the repo
  root `.env` or `capmox-bootstrap/.env`
- `.tools/` — locally downloaded `kind` and `clusterctl` (gitignored)
- `.state/` — temporary kind kubeconfig, user-data, rendered manifest (gitignored)
- `../cluster/kubeconfig`, `../cluster/talosconfig` — final workload cluster
  credentials (gitignored)

## Prerequisites

The Proxmox API token and template are prepared by the parent repo:

```bash
make pve-token     # creates capmox@pve!capi in .env (with SDN.Use on vmbr0/vmbr1)
make create-template  # downloads the NoCloud image if needed and creates template VMID 9000
make template-status  # shows template/tags/image/pool info
```

### Base template

- Cluster-scoped name (default `<cluster>-talos-nocloud-qemu-<TALOS_VERSION>`) and `CAPMOX cluster: <cluster>` description
- VMID: `TALOS_TEMPLATE_VMID` (default `9000`), pinned to the cluster; refused if owned by another cluster
- Name: `talos-nocloud-qemu-<TALOS_VERSION>` (e.g. `talos-nocloud-qemu-v1.15.0`)
- Template storage: `ceph` (shared Ceph RBD); pool `templates`
- VM disks: `CAPMOX_MACHINE_STORAGE` (`local-zfs`, per-PVE local folder storage)
- Built from the Talos Image Factory NoCloud image with `siderolabs/qemu-guest-agent`
- Hardware: `virtio-scsi-single` qcow2 disk, `cpu host`, agent enabled, RNG, serial socket
- Console: `serial0: socket` with default VGA
- Tags: `capi,talos,template,qemu` (override with `TALOS_TEMPLATE_TAGS`)
- No network devices baked in; CAPMOX defines them per machine template
- Rebuild with `make create-template TALOS_VERSION=<version> FORCE=1` (in `talos-test`)
- Remove template + downloaded image with `make destroy-template`

Root `.env` must contain at least:

```dotenv
PROXMOX_URL=https://pve1.lab.home.arpa:8006
PROXMOX_TOKEN=capmox@pve!capi
PROXMOX_SECRET=...
PROXMOX_SOURCENODE=pve1
TEMPLATE_VMID=9000
TALOS_VERSION=v1.15.0
```

## Run

From the repository root:

```bash
# 1. Download kind/clusterctl into capmox-bootstrap/.tools and create the
#    temporary kind cluster with CAPI/CAPMOX/Talos/IPAM providers installed.
make bootstrap

# 2. Apply the cluster manifests, wait for control plane + workers, and write
#    cluster/kubeconfig and cluster/talosconfig.
make cluster

# Optional: inspect kind bootstrap status.
make bootstrap-status

# 3. Install the same providers into the workload Talos cluster, pivot with
#    clusterctl move, and verify the target controllers reconcile the cluster.
make pivot

# Optional: inspect workload cluster status (after pivot).
make cluster-status

# 4. After verifying the pivot, delete the temporary kind cluster.
make bootstrap-delete
```

Direct scripts remain available under `capmox-bootstrap/scripts/`.

After the pivot the cluster is self-managed and the common Talos repo targets
(`make cert-manager`, `make ingress`, `make monitoring`, ...) use
`cluster/kubeconfig` and `cluster/talosconfig` as before.

## Configuration notes

- CAPMOX machines use VMID range `CAPMOX_VMID_START`–`CAPMOX_VMID_END`
  (default `30000`–`30099`; keep `TEMPLATE_VMID` 9000 and other clusters
  outside it).
- Provider, tool and version pins live in `capmox-bootstrap/env.example`
  (`KIND_VERSION`, `CLUSTERCTL_VERSION`, `CAPI_VERSION`, `CAPMOX_VERSION`,
  `CABPT_VERSION`, `CACPPT_VERSION`, `IPAM_VERSION`, ...).
- CAPMOX writes static cloud-init network config from IPAM (it has no DHCP
  option in `ProxmoxMachineTemplate`), so the cluster uses two static ranges:
  - `net0` on `vmbr0`: `172.30.0.50-172.30.0.59/24`, gateway `172.30.0.1`, DNS `172.30.0.1`
  - `net1` on `vmbr1`: `172.16.173.40-172.16.173.49/24`, gateway `172.16.173.1`, VIP `172.16.173.30`
- The lab IP (`net1`) is CAPMOX's default network, so CAPI machine addresses and
  the Talos endpoints use the reachable `172.16.173.x` address. The NAT network
  (`net0`) supplies the lower-metric default route/DNS for internet access.
- The lab step-ca root (`STEPCA_URL/roots.pem`) is fetched at render time and
  injected into Talos machine configs as a `TrustedRootsConfig`.
- IPAM: `ProxmoxCluster.spec.ipv4Config` provides the default `net1` (lab) pool;
  a `GlobalInClusterIPPool` provides `net0` (NAT) with gateway metric 100.
- Delete a workload cluster with `kubectl --kubeconfig cluster/kubeconfig -n capi delete cluster talos-test`.
