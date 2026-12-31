# CAPMOX notes

## CPU type for spawned nodes

CAPMOX `ProxmoxMachineTemplate` can set sockets, cores, memory, disks and
network, but it has **no CPU-type field**: it cannot set `cpu` (`host`,
`x86-64-v2`, the Proxmox default `kvm64`, ...).

Cloned VMs inherit `cpu` from the Proxmox template they are cloned from. The
per-node lab templates (`9001` on pve1, `9002` on pve2, `9003` on pve3;
`talos-test-talos-nocloud-qemu-v1.15.0`) have `cpu: host`, so CAPMOX clones get
`cpu: host` as well.

To use a different CPU type for a node or cluster, create a dedicated Proxmox VM
template with the desired `cpu:` value (for example clone one of the per-node
templates, set `cpu: x86-64-v2`, and convert it to a template), then point the
`ProxmoxMachineTemplate` at it (with `sourceNode`/`templateID` or a matching
`templateSelector`).

The cluster uses one template per PVE node (`TALOS_TEMPLATE_VMIDS`,
`pve1=9001 pve2=9002 pve3=9003`), each stored on that node's local storage.
CAPMOX cannot clone a shared-storage template directly to non-shared local
storage on another node via the Proxmox API, so the patched CAPMOX image
selects the local template matching the target node. No post-create VM config
override or SSH access to Proxmox is needed.


## cert-manager ownership

`clusterctl init` installs cert-manager in the workload cluster without Helm
ownership metadata. `make cert-manager` detects and reuses that installation
(waiting for its deployments to be Ready), creates the `step-ca-acme`
`ClusterIssuer`, configures CoreDNS lab forwarding, and only falls back to a
Helm install if cert-manager is absent. Keep `CERT_MANAGER_VERSION` aligned with
CAPI's bundled cert-manager version; do not try to `helm upgrade`/adopt the
clusterctl-managed release.
