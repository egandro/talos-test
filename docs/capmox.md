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
(waiting for its deployments to be Ready), creates the `step-ca-acme`, `step-ca-acme-public` and
`step-ca-acme-management` `ClusterIssuer`s, configures CoreDNS lab forwarding, and only falls back to a
Helm install if cert-manager is absent. Keep `CERT_MANAGER_VERSION` aligned with
CAPI's bundled cert-manager version; do not try to `helm upgrade`/adopt the
clusterctl-managed release.

## Resource limits (RAM and CPU)

### RAM: `CAPMOX_MEMORY_ADJUSTMENT` (`schedulerHints.memoryAdjustment`)

CAPMOX's scheduler reserves memory per Proxmox node as
`node RAM reported by Proxmox × memoryAdjustment / 100`, then subtracts the
configured memory (`MaxMem`) of every non-template VM/CT on the node
(stopped ones included; templates are ignored). It refuses a clone with
`InsufficientMemoryError` when the request does not fit. Reference:
[CAPMOX node over-/underprovisioning](https://github.com/ionos-cloud/cluster-api-provider-proxmox/blob/main/docs/advanced-setups.md#node-over--underprovisioning).

- `0`: memory scheduling disabled (a single VM still cannot exceed node RAM)
- unset/`100`: CAPMOX default (up to 100% of reported node RAM)
- `<100`: headroom for host/other services; `>100`: overcommit

Calculate it as:

```
memoryAdjustment = desired VM RAM budget per node / Proxmox-reported node RAM × 100
```

This lab: all three PVE containers share one 62.6 GiB host and each reports
the full 62.6 GiB. Per node steady state is 4 GiB control plane + 8 GiB worker
= 12 GiB, so `12 / 62.6 ≈ 19%` → `CAPMOX_MEMORY_ADJUSTMENT=20` (12.5 GiB) keeps
the current VMs and blocks anything that would overcommit the host. Setting it
too low makes scale-ups/rollouts fail with `InsufficientMemoryError` (can latch
as terminal `VMProvisionFailed`, upstream issue #864). The value is rendered
into `ProxmoxCluster.spec.schedulerHints.memoryAdjustment` by
`capmox-bootstrap/scripts/render-manifests.py`; `make talos-cluster` re-renders
and applies it.

### CPU: `TALOS_TEMPLATE_CPULIMIT` (Proxmox `cpulimit`)

CAPMOX has no CPU scheduling check or CPU limit field; it only sets
`numCores`/`numSockets`. Proxmox's per-VM `cpulimit` is a hard CPU quota in
cores (fractional allowed, `0`–`128`, default `0` = no limit), enforced for the
whole VM regardless of vCPU count. Proxmox manual: "If the computer has 2 CPUs,
it has total of '2' CPU time. Value '0' indicates no CPU limit." See
[qm.conf(5)](https://pve.proxmox.com/pve-docs/qm.conf.5.html) and
[qm(1)](https://pve.proxmox.com/pve-docs/qm.1.html).

Clones inherit `cpulimit` from the template: CAPMOX only rewrites
sockets/cores/memory/description/network/tags after cloning, so the template
value survives (same mechanism as `cpu: host`). `make create-templates` passes
`--cpulimit` when `TALOS_TEMPLATE_CPULIMIT` is non-zero.

Calculate it as:

```
cpulimit per VM = CPU cores you are willing to give all VMs on a node / number of VMs on that node
```

Lab: 6 Talos VMs (2 vCPU each = 12 vCPU) on an 8-core host shared with Ceph
and the Proxmox containers. `TALOS_TEMPLATE_CPULIMIT=1` caps each VM at one
host core → at most 6 cores for VMs, leaving 2 for host/Ceph/Proxmox.
To apply to existing templates/VMs without recreating them:
`qm set <vmid> --cpulimit 1` on the node (templates `9001-9003`, VMs in the
`capi` pool); `make destroy-templates && make create-templates` recreates the
templates with the new value.
