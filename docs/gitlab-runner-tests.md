# GitLab Runner test flavor (airgap)

The `airgap` runner is for CI/k8s workload tests without internet access. It
runs on the existing worker nodes; isolation comes from Kubernetes
NetworkPolicies in the `gitlab-runner-airgap` namespace.

| Runner | Nodes | Notes |
| --- | --- | --- |
| `airgap` | existing workers | tag `airgap`, no internet |

## Install / manage

Part of `make all`, or by hand:

```bash
make gitlab-runner-airgap
```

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
| Job pods | DNS (CoreDNS), GitLab and registry (`OFFICE_INGRESS_IP` and office-ingress), plus `GITLAB_RUNNER_AIRGAP_ALLOW_CIDRS` |
| Runner manager | DNS, GitLab and registry, Kubernetes API (`6443` on the lab /24) |

Everything else is denied. This is IP based (no hostname rules); kubelet still
pulls job images from the node, which NetworkPolicy does not cover. On a
cluster created earlier, patch control planes with `KubeFlannelCNIConfig`
(`kubeNetworkPoliciesEnabled: true`) and re-apply the flannel manifest.

Test it from a job: `git clone` of a GitLab project works, `curl https://example.com`
fails.

Jobs opt in with `tags: [airgap]`. No runner takes untagged jobs, including
default (`tags: [default]`).
