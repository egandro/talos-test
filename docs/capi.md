# CAPI worker node failure and replacement

What happens when worker nodes die (for example, 5 of 8 workers were on a
Proxmox node that goes down) depends on which layer you look at.

## Kubernetes: reschedules pods, not nodes

- The Nodes become `NotReady`.
- Deployments/ReplicaSets recreate pods on the surviving Ready workers (3 of 8
  in this example).
- Kubernetes does **not** create replacement worker VMs/nodes.
- A single-replica pod has a gap until eviction/reschedule; multiple replicas
  keep serving.

## CAPI: keeps the desired Machine count, but doesn't remediate unhealthy Nodes by itself

A `MachineDeployment` with `replicas: 8` keeps 8 `Machine` objects. It creates a
replacement only when a `Machine` is deleted.

Stopped/dead VMs whose `Machine` objects still exist do not trigger new
machines: without a `MachineHealthCheck`, the cluster stays at 8 Machine
objects with only 3 Ready Nodes.

## Remediation with `MachineHealthCheck`

Configure a `MachineHealthCheck` to delete unhealthy Machines; the
`MachineDeployment` then creates replacements (5 new workers in this example),
and CAPMOX provisions new VMs on available Proxmox nodes:

```yaml
apiVersion: cluster.x-k8s.io/v1beta2
kind: MachineHealthCheck
metadata:
  name: talos-test-workers
  namespace: capi
spec:
  clusterName: talos-test
  selector:
    matchLabels:
      cluster.x-k8s.io/cluster-name: talos-test
      node-role.kubernetes.io/node: ""
  unhealthyConditions:
    - type: Ready
      status: Unknown
      timeout: 300s
    - type: Ready
      status: "False"
      timeout: 300s
  maxUnhealthy: 40%
  nodeStartupTimeout: 10m
```

Notes:

- `capmox-bootstrap` does not currently ship a `MachineHealthCheck`; the
  example above is what enables automatic worker replacement.
- Scope the selector so the deliberately pinned local-storage test node is not
  remediated unintentionally.
- `maxUnhealthy` stops remediation if too many machines are unhealthy at once;
  with 5/8 down, 40% (`3` of `8`) would be exceeded while the down nodes are
  unknown/not-ready — tune `maxUnhealthy` (e.g. `62%` or `100%`) if you want
  all 5 replaced automatically in this scenario.
- Cleanup is fully automatic once the Proxmox API is reachable: CAPMOX
  deletes the old VMs and their disks on Proxmox, removes the `ProxmoxMachine`
  finalizer, CAPI removes the stale Node, and the `MachineDeployment` creates the
  replacement Machines. No manual cleanup is needed.

## Storage on rescheduled pods

What happens to a rescheduled pod's volume depends on the StorageClass:

- `ceph-csi` CephFS: mounts on the new node directly, no node-bound attach
  (`docs/ceph.md`).
- Proxmox `pve-storage`: reattached to the new node's VM after clearing any
  stale node/VolumeAttachment (`docs/proxmox-csi.md`).
- `pve2-local-storage`: pinned to `zone=pve2`, stays `Pending` if pve2 is gone.
