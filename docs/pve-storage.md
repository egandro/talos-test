# Proxmox CSI storage (`pve-storage`)

Installs the [Proxmox CSI plugin](https://github.com/sergelogvinov/proxmox-csi-plugin)
and creates a Kubernetes StorageClass named `pve-storage` backed by the Proxmox
storage `shared`.

## Install

Run after the cluster exists (`cluster/kubeconfig` is ready):

```bash
make pve-storage
```

This only uses `cluster/kubeconfig` (no SSH to Proxmox). It:

- reuses `PROXMOX_URL`, `PROXMOX_TOKEN`, `PROXMOX_SECRET` from `.env`
- labels nodes with `topology.kubernetes.io/region=lab` (and, on CAPMOX
  clusters, `topology.kubernetes.io/zone=<proxmox-node>`)
- creates the `csi-proxmox` namespace with privileged PodSecurity
- installs the pinned Helm chart (`PROXMOX_CSI_VERSION`, default `0.5.17`)
- creates the `pve-storage` StorageClass with:
  - `storage: shared`
  - `fstype: ext4`
  - `reclaimPolicy: Delete`
  - `allowVolumeExpansion: true`
  - `volumeBindingMode: WaitForFirstConsumer`
  - **`storageFormat: qcow2`**
  - **`ssd: "true"`**
  - **`discard: "on"`**

The plugin token needs VM disk/config permissions on the cluster VMs and
`Datastore.Allocate*`/`Datastore.Audit` on `shared`. The CAPMOX token created by
`make pve-token` has these for VMs in pool `capi` and storage `shared`.

Override the StorageClass defaults in `.env`:

```dotenv
PROXMOX_CSI_STORAGE=shared
PROXMOX_CSI_STORAGE_CLASS=pve-storage
PROXMOX_CSI_FSTYPE=ext4
PROXMOX_CSI_SSD=true
PROXMOX_CSI_STORAGE_FORMAT=qcow2
PROXMOX_CSI_DISCARD=on
PROXMOX_CSI_DEFAULT_STORAGE_CLASS=false
```

Changing these settings affects newly created volumes. Existing PVs keep the
format/settings they were created with (a migration/recreate is required to
change an existing disk).

## Test

```bash
make pve-storage-test
```

Deploys namespace `pve-storage-test` with:

- a 1Gi PVC (`hello-data`) on `pve-storage`
- an init container writing `hello from pve-storage` to
  `/usr/share/nginx/html/index.html` on the PVC
- a small nginx deployment and ClusterIP service

Inspect it:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl -n pve-storage-test get pvc,pods,svc
kubectl -n pve-storage-test port-forward svc/pve-storage-test 8080:80
# in another terminal:
curl http://localhost:8080
```

The PVC becomes a Proxmox disk on `shared` attached to the node's VM (e.g.
`scsi1: shared:...pvc-....qcow2` with `ssd=1` and discard enabled). Anything
written to the mount lives on that disk and persists across pod restarts.

Remove the test:

```bash
make pve-storage-test-remove
```

Deletes namespace `pve-storage-test`; because `reclaimPolicy: Delete`, the PV
and its Proxmox disk are deleted too.

## Pin storage to a node

There are two ways to control placement, depending on what you mean by "pin":

### Pin a pod/PVC to a Kubernetes node

Add `nodeSelector` or `nodeAffinity` to the pod:

```yaml
spec:
  nodeSelector:
    kubernetes.io/hostname: talos-test-control-plane-vfhpg
```

With `volumeBindingMode: WaitForFirstConsumer`, the CSI volume is provisioned
and attached on the node where the pod is scheduled.

### Restrict a StorageClass to a Proxmox zone

`allowedTopologies` restricts where volumes from a StorageClass can be used:

```yaml
storageClass:
  - name: pve-storage-pve1
    storage: shared
    reclaimPolicy: Delete
    fstype: ext4
    ssd: "true"
    extraParameters:
      storageFormat: qcow2
      discard: "on"
    allowedTopologies:
      - matchLabelExpressions:
          - key: topology.kubernetes.io/region
            values:
              - lab
          - key: topology.kubernetes.io/zone
            values:
              - pve1
```

The nodes need matching `topology.kubernetes.io/region` and
`topology.kubernetes.io/zone` labels (`make pve-storage` sets them for CAPMOX
clusters; check with `kubectl get nodes -L topology.kubernetes.io/region,topology.kubernetes.io/zone`).

## Local-storage test on a pve2 node (`pve2-local-test`)

Tests a node-local Proxmox storage (`local`) on `pve2` by spawning a dedicated
CAPMOX node on `pve2`:

```bash
make pve2-local-test
```

What it creates:

- a `MachineDeployment` / `ProxmoxMachineTemplate`
  (`talos-test-pve2-local`) with `allowedNodes: [pve2]`, cloning template
  `9000`, 8 cores, 4 GiB RAM, 32 GiB root disk
- a Talos node labelled `pve2-local-test=true`,
  `topology.kubernetes.io/region=lab`, `topology.kubernetes.io/zone=pve2`
- StorageClass `pve2-local-storage` using Proxmox `local` storage with
  `allowedTopologies` pinned to zone `pve2` (qcow2, ssd, discard, ext4)
- namespace `pve2-local-test` with a 1Gi PVC and a pinned hello-world nginx

The script only talks to the Kubernetes API (kubectl); no SSH to Proxmox is
needed. The CAPMOX/CSI token needs `PVEDatastoreAdmin` on `local` (handled by
`make pve-token` / `CAPMOX_DATASTORES`, and already applied on the lab cluster).

Remove everything (nginx, PVC/PV + local Proxmox disk, StorageClass, and the
spawned node/VM):

```bash
make pve2-local-test-remove
```

The node's CPU type comes from the cloned VM template (CAPMOX has no CPU-type
field); see [`capmox.md`](capmox.md#cpu-type-for-spawned-nodes).

## Uninstall

```bash
make pve-storage-remove
```

Removes the Helm release, StorageClass and `csi-proxmox` namespace. The Proxmox
user/token is left in place.
