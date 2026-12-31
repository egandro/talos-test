# Tuppr (Talos and Kubernetes upgrades)

[tuppr](https://github.com/home-operations/tuppr) is a Kubernetes controller
that automates Talos and Kubernetes upgrades. Declare a target version with a
`TalosUpgrade` or `KubernetesUpgrade` resource and tuppr drives the rollout
(drain, upgrade, reboot, health checks) node by node.

## Targets

| Target | What it does |
| --- | --- |
| `make tuppr` | Install/upgrade the tuppr Helm chart in `TUPPR_NAMESPACE` |
| `make tuppr-talos` | Apply `TalosUpgrade` `cluster` with `TUPPR_TALOS_VERSION` |
| `make tuppr-k8s` | Apply `KubernetesUpgrade` `kubernetes` with `TUPPR_KUBERNETES_VERSION` |
| `make tuppr-remove` | Remove the Helm release, upgrade CRDs and namespace |

Settings in `env.sample`:

```dotenv
TUPPR_VERSION=0.5.18
TUPPR_NAMESPACE=system-upgrade
TUPPR_TALOS_VERSION=v1.15.0
TUPPR_KUBERNETES_VERSION=v1.37.1
```

The install target uses `cluster/kubeconfig` (Helm/kubectl only, no SSH).
Chart: `oci://ghcr.io/home-operations/charts/tuppr`, pinned by
`TUPPR_VERSION`; CRDs are installed from the chart.

## Prerequisite: Talos API access

Tuppr upgrades nodes over the Talos API, so **control-plane machines** need
`kubernetesTalosAPIAccess` enabled with role `os:admin` for the tuppr
namespace. (Talos rejects this feature on worker machines: "feature Kubernetes
Talos API Access can only be enabled on control plane machines".)

```yaml
machine:
  features:
    kubernetesTalosAPIAccess:
      enabled: true
      allowedRoles:
        - os:reader
        - os:admin
      allowedKubernetesNamespaces:
        - kube-system
        - system-upgrade
```

- New CAPMOX clusters get this automatically from
  `capmox-bootstrap/scripts/render-manifests.py` (control-plane patches only).
- For an existing cluster, apply the feature patch to each control-plane node,
  for example:

  ```bash
  export TALOSCONFIG="$PWD/cluster/talosconfig"
  talosctl -n <node-ip> patch machineconfig --patch @tuppr-api-access.yaml
  ```

  where `tuppr-api-access.yaml` contains the `machine.features` snippet above.
  The node may reboot to apply the feature. Tuppr cannot upgrade nodes until
  this is in place on the control planes.

## Install

```bash
make tuppr
```

Verify:

```bash
kubectl --kubeconfig cluster/kubeconfig -n system-upgrade get pods
```

## Upgrade Talos

Set the target version and run:

```bash
# edit .env or override on the command line:
make tuppr-talos TUPPR_TALOS_VERSION=v1.15.1
```

This applies a `TalosUpgrade` named `cluster` in `system-upgrade` (a leading
`v` is added if missing). Watch it:

```bash
kubectl --kubeconfig cluster/kubeconfig -n system-upgrade get talosupgrade cluster -w
kubectl --kubeconfig cluster/kubeconfig -n system-upgrade describe talosupgrade cluster
```

Tuppr upgrades to exactly the version specified. It does **not** enforce
Talos's sequential minor-version upgrade path (e.g. v1.14 -> v1.15 -> v1.16);
choose valid next versions yourself.

Note: this upgrades existing nodes only. New nodes still clone template `9000`
with its old Talos image; rebuild it for future nodes with:

```bash
./scripts/capmox/create-template.sh --version <target> --force
```

and bump the bootstrap Talos version in the cluster manifests for new clusters.

## Upgrade Kubernetes

```bash
make tuppr-k8s TUPPR_KUBERNETES_VERSION=v1.38.0
```

This applies the single `KubernetesUpgrade` named `kubernetes` in
`system-upgrade` (leading `v` added if missing). There is exactly one
`KubernetesUpgrade` per cluster; re-running with a new version updates it and
starts a new rollout.

```bash
kubectl --kubeconfig cluster/kubeconfig -n system-upgrade get kubernetesupgrade kubernetes -w
kubectl --kubeconfig cluster/kubeconfig -n system-upgrade describe kubernetesupgrade kubernetes
```

A `KubernetesUpgrade` and a `TalosUpgrade` never run concurrently; whichever
starts first runs to completion and the other waits in `Pending`.

This upgrades existing nodes only. New nodes take their Kubernetes version from
the CAPI `MachineDeployment`/`TalosControlPlane` version; set it for future
nodes with:

```bash
make bootstrap-k8s VERSION=v1.38.0
```

That patches those CAPI objects, so CAPI rolls the affected nodes (new
Machines are created at the new version). For new clusters, set the bootstrap
Kubernetes version in `.env`/manifests instead.

## CAPMOX v0.9.2 deletion bug workaround

CAPMOX v0.9.2 has a known bug deleting VMs on Proxmox >= 9.2.31:

- CAPMOX calls `go-proxmox v0.8.2` `Cluster.CheckID`, which only recognizes the
  old Proxmox error `VM <id> already exists` as "VMID in use".
- Proxmox 9.2.31 returns `guest ID <id> is already in use`, so `CheckID`
  returns an error; CAPMOX never deletes the VM and the `ProxmoxMachine`
  finalizer sticks forever (`DeletionFailed`, Machine `Terminating`,
  `TalosControlPlane` `Ready=False`, `MachineDeployment` rollout blocked).
- Upstream: go-proxmox issue #377, fixed by PR #378; CAPMOX issue #972/#998,
  dependency bump PR #978 (not yet in a release as of CAPMOX v0.9.2).

Workaround in this repo:

- `make repair-proxmox-hack` (`scripts/repair-proxmox-hack.sh`) finds
  `ProxmoxMachine`s with a `deletionTimestamp` whose VM still exists in
  Proxmox, stops/deletes the VM via the Proxmox API (reusing
  `PROXMOX_URL`/`PROXMOX_TOKEN`/`PROXMOX_SECRET`), and annotates the object to
  kick CAPMOX out of backoff. CAPMOX then sees the VMID free, removes the
  finalizer, and the CAPI rollout continues.
- `make bootstrap-k8s VERSION=...` runs this repair loop automatically while
  waiting for the CAPI rollout (`BOOTSTRAP_K8S_TIMEOUT`, default 1800s).
- This is a temporary workaround; remove it once CAPMOX ships a release with
  `go-proxmox` that includes the `CheckID` fix (bump `CAPMOX_VERSION`).

## Uninstall

```bash
make tuppr-remove
```

Removes the Helm release, the `TalosUpgrade`/`KubernetesUpgrade` CRDs and the
`system-upgrade` namespace. The Talos machine-config prerequisite remains.
