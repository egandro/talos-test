# GitLab Runner test flavors (fastlane, airgap)

Two extra GitLab runners are for CI/k8s workload tests.

`fastlane` uses its own CAPMOX/CAPI `MachineDeployment` worker nodes created by
`scripts/nodegroup.sh`.

`airgap` uses the existing worker nodes; its isolation comes from Kubernetes
NetworkPolicies in the `gitlab-runner-airgap` namespace, not a dedicated node.

| Group | Nodes | Runner |
| --- | --- | --- |
| `fastlane` | dedicated nodes labeled `runner=true fastlane=true`, tainted `fastlane=true:NoSchedule` | tag `fastlane` |
| `airgap` | existing workers | tag `airgap`, no internet |

## Install / manage

Part of `make all`, or by hand:

```bash
make fastlane-create                  # create nodes, join, label, taint (COUNT=3 to scale)
make fastlane-status
make fastlane-drop FORCE=1 YES=1      # delete the whole group
make fastlane-taint                   # re-apply labels and taint
make gitlab-runner-fastlane           # the runner for this group

make gitlab-runner-airgap             # airgap runner on existing workers

make nodegroup-create GROUP=<group> [COUNT=N]
make nodegroup-drop GROUP=<group> [FORCE=1] [YES=1]
make nodegroup-status|nodegroup-taint|nodegroup-prune GROUP=<group>
```

`fastlane` is configured by `TALOS_FASTLANE_*` in `env.sample` / `.env`
(count, cores, memory, disk, `VM_ID_BASE`/`VM_ID_END`, `LABELS`, `TAINTS`).
`nodegroup.sh` copies the cluster's worker `ProxmoxMachineTemplate` and
`TalosConfigTemplate` into group-specific resources (`<cluster>-<group>`),
creates a `MachineDeployment` with the group sizing and VMID range, waits for
the nodes and applies labels/taints. `drop` deletes the whole group (the CAPI
Machines/VMs, templates and nodes).

## fastlane

Jobs tagged `fastlane` only schedule on the fastlane nodes; dedicated nodes so
they do not share capacity with normal workloads.

## airgap

`make gitlab-runner-airgap` installs a runner in its own namespace
(`gitlab-runner-airgap`), tagged `airgap`, on the existing worker nodes. No new
node is created. NetworkPolicies cut job pods and the runner manager off from
the internet.

**Why this way.** Flannel enforces Kubernetes NetworkPolicy when
`kubeNetworkPoliciesEnabled: true` is set in the `KubeFlannelCNIConfig` Talos
machine-config document (`TALOS_NETWORK_POLICIES=true`, default, applied to the
control plane by the CAPMOX renderer). No extra CNI is needed; Cilium would
only be worth it for hostname allowlists or flow logs.

What the policy allows (`config/gitlab-runner-airgap-networkpolicy.yaml.tmpl`):

| Pods | Egress allowed |
| --- | --- |
| Job pods | DNS (CoreDNS), GitLab and registry (`NGINX_IP` and ingress-nginx), plus `GITLAB_RUNNER_AIRGAP_ALLOW_CIDRS` |
| Runner manager | DNS, GitLab and registry, Kubernetes API (`6443` on the lab /24) |

Everything else is denied. This is IP based (no hostname rules); kubelet still
pulls job images from the node, which NetworkPolicy does not cover. On a
cluster created earlier, patch control planes with `KubeFlannelCNIConfig`
(`kubeNetworkPoliciesEnabled: true`) and re-apply the flannel manifest.

Test it from a job: `git clone` of a GitLab project works, `curl https://example.com`
fails.

Jobs opt in with `tags: [fastlane]` or `tags: [airgap]`. No runner takes
untagged jobs, including default (`tags: [default]`).
