# CephFS storage for Kubernetes (`ceph-csi`)

Kubernetes can mount CephFS directly from the lab's Ceph cluster using
[ceph-csi](https://github.com/ceph/ceph-csi) — **bypassing Proxmox** (no
Proxmox API, no Proxmox CSI, no Proxmox UI storage entry). The data still lives
on the **same CephFS volume** that Proxmox has mounted as its `cephfs` storage;
at runtime it is invisible to the Proxmox UI (no storage/volume entry), but it
is visible in the CephFS root and under Proxmox's `/mnt/pve/cephfs` mount.

This is separate from the Proxmox CSI plugin (`pve-storage`), which only
provisions Proxmox storage/VM disks.

- Driver / provisioner: `cephfs.csi.ceph.com`
- Works with a pre-existing CephFS directory (e.g. `/foo`) via a static PV
- Supports `ReadWriteMany`
- Proxmox keeps working unchanged (see [Where the data lives](#where-the-data-lives) and [Coexistence with Proxmox](#coexistence-with-proxmox))

## Where the data lives

The lab has one Ceph cluster with CephFS `cephfs` (metadata pool
`cephfs_metadata`, data pool `cephfs_data`):

- **Proxmox side**: storage `cephfs` (`content backup,vztmpl,iso`) is mounted on
  the PVE nodes at `/mnt/pve/cephfs` (CephFS root). Proxmox manages `dump/`
  (backups), `template/` (ISOs/CT templates), etc. Proxmox does **not** allow
  VM disk images on CephFS storage.
- **Kubernetes side**: ceph-csi connects straight to the Ceph MONs/MDS, creates
  or mounts paths directly in the CephFS root (`/foo`, dynamic subvolumes under
  `/volumes/k8s-talos-test/...`), and mounts them into pods. Nothing is registered in Proxmox
  storage config and no Proxmox API is used.

Because both use the same CephFS filesystem, a Kubernetes PVC backed by CephFS
is just a path inside that volume:

- It is **not** in `/shared`, `/var/lib/vz`, or a Proxmox `images/` directory.
- It does not show up as a Proxmox VM disk/backup/template in the UI.
- It is visible from any PVE node under `/mnt/pve/cephfs/<path>` (for example
  `/mnt/pve/cephfs/foo`), and in CephFS tools (`ceph fs subvolume ls`, ...).
- Proxmox backups do not back up the whole CephFS; back up/snapshot the K8s
  paths separately if needed.
- Deleting a PVC with `reclaimPolicy: Delete` deletes the ceph-csi subvolume;
  files there are not in Proxmox's backup/VM disk lifecycle.

## Prerequisites

1. A running Ceph cluster with CephFS (`ceph fs ls`, MON and MDS reachable from
   the Talos nodes).
2. ceph-csi installed (CephFS driver): `make cephfs-csi` installs the pinned
   chart into `ceph-csi` (namespace privileged), creates the `cephfs`
   StorageClass and marks it the default (`CEPHFS_DEFAULT_STORAGE_CLASS=true`).
   It needs the CephX Secret from step 3 (`make cephfs-token`).
3. A dedicated cephx user for Kubernetes, with caps limited to the intended
   filesystem/path (separate from Proxmox's Ceph user).

Create/update it from `talos-test` (uses the `PROXMOX_*` SSH settings and
`ceph fs authorize` on the PVE node; defaults to user `kubernetes`, path `/`,
and applies the Secret with `cluster/kubeconfig`), then install the driver:

```bash
make cephfs-token
make cephfs-csi
# restrict to a path: CEPH_K8S_PATH=/foo make cephfs-token
# rotate key: make cephfs-token ROTATE=1
# remove user + Secret: make cephfs-token DELETE=1
# remove driver + StorageClass: make cephfs-csi-remove
```

That Secret uses `data` (base64) fields. A manual equivalent with `stringData`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: cephfs-secret
  namespace: default
stringData:
  adminID: kubernetes
  adminKey: <cephx key>
  userID: kubernetes
  userKey: <cephx key>
```

(The secret keys ceph-csi expects are `adminID`/`adminKey` and
`userID`/`userKey`; in `stringData` put the plain key, in `data` its base64.)

## Existing directory: static PV (`/foo`)

Point a PV directly at the existing CephFS path:

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: cephfs-foo
spec:
  capacity:
    storage: 10Gi
  accessModes:
    - ReadWriteMany
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  csi:
    driver: cephfs.csi.ceph.com
    volumeHandle: cephfs-foo
    volumeAttributes:
      clusterID: <cluster-id>
      fsName: <cephfs-name>
      secretName: cephfs-secret
      secretNamespace: default
      path: /foo
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: cephfs-foo
  namespace: default
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: ""
  volumeName: cephfs-foo
  resources:
    requests:
      storage: 10Gi
```

`volumeHandle` must be unique; `/foo` must already exist in CephFS.

## Dynamic provisioning (StorageClass)

`make cephfs-csi` creates the default `cephfs` StorageClass (equivalent to the
following). To configure it manually or add another:

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: cephfs
provisioner: cephfs.csi.ceph.com
reclaimPolicy: Delete
allowVolumeExpansion: true
volumeBindingMode: Immediate
parameters:
  clusterID: <cluster-id>
  fsName: <cephfs-name>
  csi.storage.k8s.io/provisioner-secret-name: cephfs-secret
  csi.storage.k8s.io/provisioner-secret-namespace: default
  csi.storage.k8s.io/node-stage-secret-name: cephfs-secret
  csi.storage.k8s.io/node-stage-secret-namespace: default
```

The cephx user needs access to the CephFS data pool and MDS (or a restricted
path/subvolume group if you want to limit it). `clusterID` is the ceph-csi
cluster ID configured for the driver (often the Ceph FSID or a configured value
from the ceph-csi deployment).

## Coexistence with Proxmox

Proxmox and ceph-csi share the CephFS volume while staying independent:

- Proxmox keeps its own storage config — `cephfs` for backups/templates/ISOs
  — with its own CephX user (`admin`/PVE).
- ceph-csi talks directly to Ceph MON/MDS with its own CephX user
  (`kubernetes`) and its own CephFS paths/subvolumes; it does not use Proxmox
  storage IDs or the `pve-storage` StorageClass.
- The `pve-storage` Proxmox CSI plugin (`shared` VM disks) continues to work
  normally.
- Because it is the same CephFS filesystem, keep Kubernetes paths (e.g. `/foo`
  or `/volumes/k8s-talos-test/...`) disjoint from Proxmox content (`dump/`, `template/`).
