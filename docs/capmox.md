# CAPMOX notes

## CPU type for spawned nodes

CAPMOX `ProxmoxMachineTemplate` can set sockets, cores, memory, disks and
network, but it has **no CPU-type field**: it cannot set `cpu` (`host`,
`x86-64-v2`, the Proxmox default `kvm64`, ...).

Cloned VMs inherit `cpu` from the Proxmox template they are cloned from. The
lab template `9000` (`talos-nocloud-qemu-v1.15.0`) has `cpu: host`, so CAPMOX
clones get `cpu: host` as well.

To use a different CPU type for a node or cluster, create a dedicated Proxmox VM
template with the desired `cpu:` value (for example clone template `9000`, set
`cpu: x86-64-v2`, and convert it to a template), then point the
`ProxmoxMachineTemplate` at it:

```yaml
spec:
  template:
    spec:
      templateID: 9001
      # ...
```

or override the template ID in `.env` for the local-storage test node:

```dotenv
PVE2_LOCAL_TEST_TEMPLATE_VMID=9001
```

No post-create VM config override or SSH access to Proxmox is needed.
