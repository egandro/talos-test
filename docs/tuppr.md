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
make tuppr-status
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

Note: this upgrades existing nodes only. New nodes still clone the per-node
templates (`9001`/`9002`/`9003`) with their old Talos image; rebuild all of them
for future nodes with:

```bash
make create-templates TALOS_VERSION=<target> FORCE=1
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
the CAPI `MachineDeployment`/`TalosControlPlane` version. Run the in-place
upgrade first and wait for completion, then set the CAPI version for future and
replacement nodes:

```bash
make tuppr-k8s TUPPR_KUBERNETES_VERSION=v1.38.0
make tuppr-status   # wait until Completed, all kubelets v1.38.0
make set-capi-k8s-version CAPI_KUBERNETES_VERSION=v1.38.0
```

Running `set-capi-k8s-version` after the upgrade avoids a replacement node
booting a newer kubelet than the still-old kube-apiserver during the rollout.
It patches those CAPI objects with `OnDelete` rollout strategy: existing nodes
are not recreated, while newly created or replacement nodes start at the new
version. If a node was replaced during the first `tuppr-k8s` run and is still on
the old kubelet, run `tuppr-k8s` again to catch it. For new clusters, set the
bootstrap Kubernetes version in `.env`/manifests instead.

## Uninstall

```bash
make tuppr-remove
```

Removes the Helm release, the `TalosUpgrade`/`KubernetesUpgrade` CRDs and the
`system-upgrade` namespace. The Talos machine-config prerequisite remains.
