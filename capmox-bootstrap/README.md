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
make pve-token     # creates capmox@pve!capi in .env (with SDN.Use on vmbr0-vmbr4)
make create-templates # downloads the NoCloud image if needed; creates per-node templates 9001/9002/9003
make templates-status # shows templates/tags/image/pool info
```

### Base template

- Cluster-scoped name (default `<cluster>-talos-nocloud-qemu-<TALOS_VERSION>`) and `CAPMOX cluster: <cluster>` description
- VMIDs: `TALOS_TEMPLATE_VMIDS` (`pve1=9001 pve2=9002 pve3=9003`), one template per PVE node on its local `local-zfs`; refused if owned by another cluster
- Name: `talos-nocloud-qemu-<TALOS_VERSION>` (e.g. `talos-nocloud-qemu-v1.15.0`)
- Template storage: `local-zfs` per PVE node; pool `templates`
- VM disks: `local-zfs` per node (`CAPMOX_MACHINE_STORAGE`)
- Built from the Talos Image Factory NoCloud image with `siderolabs/qemu-guest-agent`
- Hardware: `virtio-scsi-single` qcow2 disk, `cpu host`, agent enabled, RNG, serial socket
- Console: `serial0: socket` with default VGA
- Tags: `capi,talos,template,qemu` (override with `TALOS_TEMPLATE_TAGS`)
- CAPMOX templateSelector picks the template on the target node (`templateSelector.matchTags`, patched CAPMOX image)
- No network devices baked in; CAPMOX defines them per machine template
- Rebuild all with `make create-templates TALOS_VERSION=<version> FORCE=1` (in `talos-test`)
- Remove template + downloaded image with `make destroy-templates`

Root `.env` must contain at least:

```dotenv
PROXMOX_URL=https://pve1.lab.home.arpa:8006
PROXMOX_TOKEN=capmox@pve!capi
PROXMOX_SECRET=...
PROXMOX_SOURCENODE=pve1
TALOS_TEMPLATE_VMIDS="pve1=9001 pve2=9002 pve3=9003"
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
make talos-cluster

# Add dedicated office/public ingress workers (2 per plane, pinned to separate
# Proxmox hosts). Needed for the office/public ingress controllers; can run
# before or after the pivot.
make talos-ingress-nodes

# Optional: inspect kind bootstrap status.
make bootstrap-status

# 3. Install the same providers into the workload Talos cluster, pivot with
#    clusterctl move, and verify the target controllers reconcile the cluster.
make talos-pivot

# Optional: inspect workload cluster status (after pivot).
make talos-cluster-status

# 4. After verifying the pivot, delete the temporary kind cluster.
make bootstrap-delete
```

Direct scripts remain available under `capmox-bootstrap/scripts/`.

After the pivot the cluster is self-managed and the common Talos repo targets
(`make cert-manager`, `make ingress`, `make monitoring`, ...) use
`cluster/kubeconfig` and `cluster/talosconfig` as before.

## Configuration notes

- CAPMOX machines use VMID range `CAPMOX_VMID_START`–`CAPMOX_VMID_END`
  (default `30000`–`30099`; keep template VMIDs 9001–9003 and other clusters
  outside it).
- Provider, tool and version pins live in `capmox-bootstrap/env.example`
  (`KIND_VERSION`, `CLUSTERCTL_VERSION`, `CAPI_VERSION`, `CAPMOX_VERSION`,
  `CABPT_VERSION`, `CACPPT_VERSION`, `IPAM_VERSION`, ...).
- CAPMOX writes static cloud-init network config from IPAM (it has no DHCP
  option in `ProxmoxMachineTemplate`):
  - `net0` on `vmbr0`: `172.30.0.40-172.30.0.99/24`, gateway `172.30.0.1`, DNS `172.30.0.1`
  - `net1` on `vmbr1`: `172.16.10.40-172.16.10.99/24`, gateway `172.16.10.1`, VIP `172.16.10.30`
  - `net2` on `vmbr2`: `172.16.20.40-172.16.20.99/24` (fabric, no gateway; Flannel `--iface=eth2`)
  - office ingress workers add `net3` on `vmbr3`: `172.16.30.40-172.16.30.99/24`
  - public ingress workers add `net4` on `vmbr4`: `172.16.40.40-172.16.40.99/24`
- The management IP (`net1`) is CAPMOX's default network, so CAPI machine
  addresses and the Talos endpoints use the reachable `172.16.10.x` address.
  The NAT network (`net0`) supplies the lower-metric default route/DNS for
  internet access.
- The lab step-ca root (`STEPCA_URL/roots.pem`) is fetched at render time and
  injected into Talos machine configs as a `TrustedRootsConfig`.
- IPAM: `ProxmoxCluster.spec.ipv4Config` provides the default `net1`
  (management) pool; `GlobalInClusterIPPool` resources provide `net0` (NAT,
  gateway metric 100), `net2` (fabric), and the office/public ingress node
  pools.
- `make talos-ingress-nodes` renders `manifests/ingress-node.yaml.tmpl` with
  `scripts/render-ingress-nodes.py` and labels the resulting nodes
  `ingress-plane=office` / `ingress-plane=public`.
- Delete a workload cluster with `kubectl --kubeconfig cluster/kubeconfig -n capi delete cluster talos-test`.
