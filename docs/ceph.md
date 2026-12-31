# Direct Kubernetes access to CephFS (`ceph-csi`)

Kubernetes can mount CephFS directly from an existing Ceph cluster using
[ceph-csi](https://github.com/ceph/ceph-csi) — no Proxmox in the path. This is
separate from the Proxmox CSI plugin (`pve-storage`), which only provisions
Proxmox storage/VM disks.

- Driver / provisioner: `cephfs.csi.ceph.com`
- Works with a pre-existing CephFS directory (e.g. `/foo`) via a static PV
- Supports `ReadWriteMany`
- Proxmox keeps working unchanged (see [Coexistence with Proxmox](#coexistence-with-proxmox))

## Prerequisites

1. A running Ceph cluster with CephFS (`ceph fs ls`, MON and MDS reachable from
   the Talos nodes).
2. ceph-csi installed (CephFS driver): the upstream `cephfs/kubernetes` deploy
   manifests or the ceph-csi Helm chart. It runs a controller Deployment and a
   node-plugin DaemonSet; the node plugin mounts CephFS on the host, so its
   namespace needs privileged Pod Security:
   ```bash
   kubectl --kubeconfig cluster/kubeconfig label namespace <ceph-csi-ns> \
     pod-security.kubernetes.io/enforce=privileged --overwrite
   ```
3. A dedicated cephx user for Kubernetes, with caps limited to the intended
   filesystem/path (separate from Proxmox's Ceph user).

Secret with that user's CephX ID and key:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: cephfs-secret
  namespace: default
stringData:
  adminID: kubernetes
  adminKey: <base64 cephx key>
  userID: kubernetes
  userKey: <base64 cephx key>
```

(The secret keys ceph-csi expects are `adminID`/`adminKey` and
`userID`/`userKey`; the key values are base64-encoded.)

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

To let Kubernetes create new CephFS subvolumes on demand:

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

Proxmox and ceph-csi can use the same Ceph cluster independently:

- Proxmox keeps its own storage config — `rbd` for VM disk images, `cephfs`
  (if configured via `pvesm add cephfs ...`) for backups, templates and snippets
  — with its own cephx user.
- ceph-csi talks directly to Ceph MON/MDS with its own cephx user and its own
  CephFS path/subvolumes; it does not use Proxmox storage IDs or the
  `pve-storage` StorageClass.
- The `pve-storage` Proxmox CSI plugin continues to work normally.
- Keep the users and paths/pools disjoint so the two never overwrite each
  other's disks or files.
