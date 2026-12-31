# Talos test cluster

Scripts for a Talos Kubernetes cluster (ISO provider) and a CAPMOX base VM
template (CAPMOX provider) on the Proxmox test lab.

## Setup

Copy `env.sample` to `.env` and adjust it.

## ISO workflow

Set `TALOS_PROVIDER=iso` in `.env`:

```bash
make download   # optional: download the Talos ISO
make create     # create talos-control0/1 and talos-node0/1/2 VMs
make cluster    # install Talos, bootstrap Kubernetes, configure MetalLB (ejects ISOs)
make info       # show provider resources (VMs/IPs)
make stop       # stop VMs
make destroy    # destroy VMs
make eject      # detach the Talos ISO from all VMs
```

`make destroy` removes all `talos-*` VMs. Remove `cluster/` manually to clear
generated Talos secrets and kubeconfig.

## CAPMOX workflow

Set `TALOS_PROVIDER=capmox` in `.env`:

```bash
make token            # create capmox@pve API token and ACLs, write credentials to .env
make create-template  # import Talos NoCloud image (not ISO) as disk, create Proxmox template VMID 9000
make template-status  # show template/image/pool info

# bootstrap the workload cluster with a temporary kind cluster
make bootstrap        # create kind cluster and install CAPMOX/Talos CAPI providers
make cluster          # apply manifests, wait for the workload cluster, save kubeconfig/talosconfig
make bootstrap-status # optional status
make pivot            # install providers in Talos and pivot management
make kind-delete      # remove kind after verifying the pivot
```

`make destroy` destroys CAPMOX VMs but not the base template; remove the
template and downloaded image with `make destroy-template`. `make stop`/`make
info` are available for CAPMOX VMs too.

See [`capmox-bootstrap/README.md`](capmox-bootstrap/README.md) for details, and
[`docs/capi.md`](docs/capi.md) for CAPI worker failure/replacement behavior
(`MachineHealthCheck`, scaling, pod rescheduling).

The default CAPMOX template uses VMID `TALOS_TEMPLATE_VMID` (9000), storage
`TALOS_TEMPLATE_STORAGE` (shared), and pool `TALOS_TEMPLATE_POOL` (templates).
The template is built from the Talos NoCloud qemu-guest-agent image, uses
`serial0: socket` with default VGA (same console setup as the ISO VMs), and is
tagged `capi,talos,template,qemu` (override with `TALOS_TEMPLATE_TAGS`).
Remove it with `make destroy-template`.

```bash
make cert-manager  # install cert-manager with the step-ca ACME issuer
make ingress       # install ingress-nginx
make nginx-demo    # deploy a demo site with a step-ca cert
make monitoring    # install Prometheus, Grafana and Alertmanager via Helm
make proxmox-monitoring # Proxmox VE exporter, scrape config and Grafana dashboard
make metrics-server # install metrics-server for kubectl top / HPA
make postgresql    # external PostgreSQL for GitLab
make valkey        # external Valkey for GitLab
make garage        # external Garage S3 storage for GitLab
make garage-token  # print the Garage web admin token
make gitlab        # install GitLab CE and its container registry
```

`make cluster` exits early if the cluster is already healthy.

## Network

`vmbr1` is `172.16.173.0/24`. The lab address map is in
`../proxmox-docker-testing/doc/network.md`.

See [`docs/network-vision.md`](docs/network-vision.md) for the planned
three-plane layout (management `vmbr1` + `vmbr0` NAT uplink, overlay fabric
`vmbr3`, world `vmbr4`).

Cluster-specific addresses:

- API VIP: `172.16.173.30`
- MetalLB pool: `172.16.173.222–224`
- Talos node addresses: DHCP `172.16.173.100–199`

The API VIP and MetalLB IPs float on `vmbr1` (`ens19`). Talos's built-in
Flannel CNI is used automatically; no extra CNI install is needed.

See [`docs/metallb.md`](docs/metallb.md) for separate `internal-network`
(`vmbr3`) and `external-network` (`vmbr4`) MetalLB VIP classes on dedicated
CAPMOX nodes.

## Cluster upgrades (tuppr)

```bash
make tuppr       # install the tuppr controller in system-upgrade
make tuppr-talos # apply TalosUpgrade to TUPPR_TALOS_VERSION
make tuppr-k8s   # apply KubernetesUpgrade to TUPPR_KUBERNETES_VERSION
make bootstrap-k8s VERSION=v1.37.4  # set CAPI node version for future nodes (rolls nodes)
make repair-proxmox-hack            # workaround CAPMOX v0.9.2 deletion bug (auto in bootstrap-k8s)
make tuppr-remove
```

These upgrade existing nodes only: for Talos, rebuild template 9000 with `./scripts/capmox/create-template.sh --version <target> --force`; for Kubernetes, run `make bootstrap-k8s VERSION=<target>` so new nodes bootstrap with that version (CAPI rolls affected nodes), or set the bootstrap version before creating a new cluster. `repair-proxmox-hack` is a temporary workaround for CAPMOX v0.9.2 failing VM deletion on Proxmox >= 9.2.31 (see [`docs/tuppr.md`](docs/tuppr.md#capmox-v092-deletion-bug-workaround)).

Requires `kubernetesTalosAPIAccess` (`os:admin`, namespace `system-upgrade`) on
control-plane machines; new CAPMOX clusters get it automatically. See
[`docs/tuppr.md`](docs/tuppr.md) for prerequisites (including existing-cluster
machine-config patching), watching rollouts, and versioning notes.

### DNS

The lab dnsmasq serves static records from
`../proxmox-docker-testing/dnsmasq/hosts.d/` and reloads them live via
`--hostsdir`. Add the cluster names to that directory, for example in
`extra.hosts`:

```text
172.16.173.30  talos-api.lab.home.arpa
172.16.173.222 nginx.lab.home.arpa
172.16.173.222 grafana.lab.home.arpa
172.16.173.222 prometheus.lab.home.arpa
172.16.173.222 alertmanager.lab.home.arpa
172.16.173.222 gitlab.lab.home.arpa
172.16.173.222 registry.lab.home.arpa
172.16.173.222 valkey.lab.home.arpa
172.16.173.222 postgres.lab.home.arpa
172.16.173.222 garage.lab.home.arpa
172.16.173.222 garage-admin.lab.home.arpa
172.16.173.16  ca.lab.home.arpa
```

For workstation access, add the same lines to `/etc/hosts` (or point the
workstation at the lab DNS `172.16.173.10`).

Use `https://172.16.173.30:6443` or `https://talos-api.lab.home.arpa:6443`.
Use the individual node IPs with `talosctl`, not the VIP. See
[`docs/talos.md`](docs/talos.md) for node access (no SSH; `talosctl -n <ip>`,
`kubectl debug node/...`, Proxmox console).

## TLS

`make cert-manager` installs cert-manager and creates the `step-ca-acme`
ClusterIssuer. It also adds the `acme` provisioner to step-ca if it is missing
(using `STEPCA_PASSWORD` from `.env`) and forwards `lab.home.arpa` DNS lookups
to the lab dnsmasq.

`make ingress` installs ingress-nginx with its LoadBalancer pinned to
`172.16.173.222`, and `make nginx-demo` deploys a demo nginx at `https://nginx.lab.home.arpa` with a
certificate from step-ca (`nginx-demo-tls`).

## Monitoring

`make monitoring` installs [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack)
(Prometheus, Grafana, Alertmanager, node-exporter, kube-state-metrics) into the
`monitoring` namespace.

All UIs share the ingress-nginx address `172.16.173.222`:

| Endpoint | URL | Authentication |
| --- | --- | --- |
| Grafana | `https://grafana.lab.home.arpa` | `admin` / `GRAFANA_ADMIN_PASSWORD` (default `changeme`) |
| Prometheus | `https://prometheus.lab.home.arpa` | none |
| Alertmanager | `https://alertmanager.lab.home.arpa` | none |

See [`docs/monitoring.md`](docs/monitoring.md) for credentials, Freelens
configuration, storage and uninstall details.

Add the DNS records above before running `make monitoring`: step-ca needs
to resolve these names for the ACME HTTP-01 challenge. Certificates are issued
by the `step-ca-acme` ClusterIssuer.

The script installs `local-path-provisioner` as the default StorageClass if the
cluster has none. Prometheus keeps 7 days / 8 GiB in a 10 Gi volume, Grafana
uses 2 Gi and Alertmanager 1 Gi. Local storage is node-local; GitLab's Gitaly
and database volumes use the same class, while GitLab objects live in Garage.

Prometheus is configured to discover ServiceMonitors, PodMonitors, ScrapeConfigs
and PrometheusRules in all namespaces. Grafana's dashboard sidecar also searches
all namespaces, so GitLab and GitLab Runner dashboards can be added later
without changing the monitoring release.

`make monitoring-notifications` sends Grafana and Alertmanager alerts to the
lab's ntfy server; see [`docs/ntfy.md`](docs/ntfy.md).

See [`docs/grafana.md`](docs/grafana.md) for importing and provisioning
dashboards, the GitLab and GitLab Runner dashboard recommendations, and the
Proxmox cluster dashboard.

`make proxmox-monitoring` installs `prometheus-pve-exporter` as the
`proxmox-monitoring` workload, creates the read-only
`prometheus@pve!proxmox-monitoring` API token, and downloads and provisions the
**Proxmox via Prometheus** dashboard. It targets the PVE `vmbr1` addresses
`172.16.173.11–13`.

Talos runs the control plane components on localhost, so the
`kubeControllerManager`, `kubeScheduler`, `kubeProxy` and `kubeEtcd` scrape
targets are disabled. Nodes, kubelet/cAdvisor, kube-state-metrics,
node-exporter, the API server and CoreDNS are monitored. Etcd metrics can be
enabled later with a Talos machine-config patch that exposes port `2381`.

Remove the stack with:

```bash
./scripts/install-monitoring.sh --uninstall
```

`local-path-provisioner` is kept because GitLab will use it.

## Proxmox CSI storage (`pve-storage`)

Installs the [Proxmox CSI plugin](https://github.com/sergelogvinov/proxmox-csi-plugin)
and creates a StorageClass named `pve-storage` backed by Proxmox storage `shared`.
After the cluster exists this only uses `cluster/kubeconfig` (no SSH to Proxmox):
it reuses `PROXMOX_URL`/`PROXMOX_TOKEN`/`PROXMOX_SECRET` from `.env`, labels the
nodes for the `lab` region (and CAPMOX Proxmox zones), and installs the chart.

```bash
make pve-storage       # install CSI plugin + pve-storage StorageClass
make pve-storage-test  # deploy tiny nginx hello-world on a 1Gi pve-storage PVC
```

The test creates namespace `pve-storage-test` with a 1Gi PVC (`hello-data`), a
small nginx deployment and a ClusterIP service. The file served is written by
an init container to `/usr/share/nginx/html/index.html` on the PVC.

Check it:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl -n pve-storage-test get pvc,pods,svc
kubectl -n pve-storage-test port-forward svc/pve-storage-test 8080:80
# in another terminal:
curl http://localhost:8080
```

A PVC on `pve-storage` becomes a disk image on the Proxmox `shared` storage,
formatted and attached to the node's VM; anything written to the mount is stored
there and persists across pod restarts. The StorageClass has
`reclaimPolicy: Delete`, so deleting the PVC deletes the Proxmox disk.
New volumes default to `storageFormat: qcow2`, `ssd: "true"` and `discard: "on"`
(override with `PROXMOX_CSI_STORAGE_FORMAT`, `PROXMOX_CSI_SSD`,
`PROXMOX_CSI_DISCARD`). Existing volumes keep their original format/settings.

Remove the test and its volume:

```bash
make pve-storage-test-remove
# equivalent:
kubectl delete namespace pve-storage-test
```

Remove the CSI plugin and StorageClass (the Proxmox token/user is kept):

```bash
make pve-storage-remove
```

Settings are in `env.sample` (`PROXMOX_CSI_VERSION`, `PROXMOX_CSI_STORAGE`,
`PROXMOX_CSI_STORAGE_CLASS`, `PROXMOX_CSI_TEST_PVC_SIZE`, ...).
The existing CAPMOX API token has the CSI permissions for VMs in pool `capi` and
storage `shared`; if you run it on an ISO cluster whose VMs are not in that pool,
grant the CSI token `VM.Audit`/`VM.Config.Disk` on those VMs (or use a dedicated
`kubernetes-csi@pve` token with the `CSI` role).

Local-storage test (spawns a node on `pve2`, pins a `local` StorageClass and
nginx to `pve2`, removes both on teardown):

```bash
make pve2-local-test         # spawn node + StorageClass + nginx test
make pve2-local-test-remove  # remove nginx/PVC/disk + StorageClass + node
```

See [`docs/pve-storage.md`](docs/pve-storage.md) for full details on the
StorageClass parameters, tests, and uninstall, [`docs/capmox.md`](docs/capmox.md)
for CAPMOX CPU-type/template notes, and [`docs/ceph.md`](docs/ceph.md) for
direct CephFS access from Kubernetes via ceph-csi.

## GitLab CE

GitLab CE is installed from the GitLab Helm chart with external PostgreSQL,
Valkey and Garage S3 storage.

| Service | Endpoint |
| --- | --- |
| GitLab | `https://gitlab.lab.home.arpa` |
| GitLab SSH | `ssh://git@gitlab.lab.home.arpa:10222` |
| Registry | `https://registry.lab.home.arpa` |
| Valkey | `valkey.lab.home.arpa:6379` |
| PostgreSQL | `postgres.lab.home.arpa:5432` |
| Garage S3 | `https://garage.lab.home.arpa` |
| Garage admin | `https://garage-admin.lab.home.arpa` |

Root login uses `GITLAB_ROOT_PASSWORD`. GitLab rejects `root` as a password
(minimum 8 characters), so `env.sample` uses `LabGit2026!`; generate a real one
with `openssl rand -base64 24`.

See [`docs/gitlab.md`](docs/gitlab.md) for install order, credentials,
OpenSSL commands, monitoring and resource notes.

`make gitlab` also creates the **GitLab** Grafana dashboard ConfigMap from
`config/grafana-dashboards/gitlab.json`.

`make metrics-server` installs metrics-server for `kubectl top`, the GitLab HPAs
and Freelens pod metrics.

## Node DNS and the lab names (image pulls)

Image pulls are done by the node's container runtime, which uses the **node's own DNS**, not
CoreDNS. The nodes get their DNS server from DHCP (`172.30.0.1`), and that server does not know
`*.lab.home.arpa`, so a pull from `registry.lab.home.arpa` (GitLab registry) or `artifacts.lab.home.arpa`
failed with `lookup ... on 127.0.0.53:53: no such host`, even though pods resolve the names (CoreDNS
forwards to the lab dnsmasq). The GitLab registry had the same problem.

`make lab-hosts` is the workaround: it adds Talos `machine.network.extraHostEntries`
(the node's `/etc/hosts`) on all nodes, no reboot, mapping `NGINX_IP` to the GitLab, registry and
Artifact Keeper host names. `make cluster-use-gitlab-registry` and `make cluster-use-ak-registry` run it
itself. Notes:

- The entries must follow `NGINX_IP`; rerun the target if the ingress address changes. Re-running is
  safe: names a node already has are skipped (Talos appends list entries, so earlier versions piled
  up duplicates; they are harmless). More names go in `.env`: `LAB_EXTRA_HOST_ALIASES="a.lab.home.arpa"`
  (names for `NGINX_IP`) and `LAB_EXTRA_HOST_ENTRIES="172.16.173.50 nas.lab.home.arpa;10.0.0.5 x y"`
  (other IPs), see `env.sample`.
- `./scripts/lab-hosts.sh --uninstall` removes the whole `extraHostEntries` list.
- The proper fix is a DNS server for the nodes that knows the lab names (for example the lab
  dnsmasq on `172.16.173.10`, which also forwards public names) set in the machine config
  (`machine.network.nameservers`) or handed out by DHCP.
- Check on a node: `talosctl -e <cp-ip> -n <node-ip> read /etc/hosts`.
- The GitLab registry keeps its data in Garage and by default redirects pulls to Garage's in-cluster
  address, which the nodes cannot resolve either. `registry.storage.redirect.disable: true` in
  `config/gitlab-values.yaml.tmpl` makes the registry stream the layers itself.

## Artifact Keeper

`make artifact-keeper` installs [Artifact Keeper](https://github.com/artifact-keeper/artifact-keeper)
with its Helm chart (`make artifact-keeper-remove` uninstalls it). It is not part of `make all`.
See [`docs/artifact-keeper.md`](docs/artifact-keeper.md) for DNS, the admin user and installing
the `ak` CLI on Debian, Alpine and Arch. `make ak-login` / `make ak-logout` log the local `ak` CLI
in and out, and `make cluster-use-ak-registry` makes the cluster pull images from its registry.

## Node groups and extra runners

Optional groups of extra worker nodes, managed by `scripts/iso/nodegroup.sh`. They
are created by `make all` (the `gitlab-runner-fastlane` and `gitlab-runner-airgap`
targets create the VMs if none exist), or by hand with the commands below. Each group has its own VMs, a
label and a taint, so only pods that select the label and tolerate the taint run
there. A group is defined by `TALOS_<GROUP>_*` settings in `env.sample` /
`.env` (count, sizing, `VM_ID_BASE`, and optional `VM_PREFIX`, `LABELS`,
`TAINTS`; see the header of the script). Adding a group means adding its
settings; no script changes.

| Group | Nodes | Label / taint | Runner |
| --- | --- | --- | --- |
| `fastlane` | `talos-fast0..` | `runner=true fastlane=true` / `fastlane=true:NoSchedule` | tag `fastlane` |
| `airgap` | `talos-airgap0..` | `runner=true airgap=true` / `airgap=true:NoSchedule` | tag `airgap`, no internet |

```bash
make fastlane-create                  # VMs, join, label, taint (COUNT=3 to scale)
make fastlane-status
make fastlane-drop NODES=talos-fast2  # cordon, wait for jobs, drain, destroy VM
make fastlane-drop FORCE=1 YES=1      # all nodes, no waiting, no prompt
make fastlane-prune                   # clean up after VMs that were deleted by hand
make fastlane-taint                   # re-apply labels and taint
make gitlab-runner-fastlane           # the runner for this group

make airgap-create                    # same commands for the airgap group
make gitlab-runner-airgap

make nodegroup-create GROUP=<group>   # generic form, also nodegroup-drop/-status/...
```

Jobs opt in with `tags: [fastlane]` or `tags: [airgap]`. No runner takes
untagged jobs, the default one included (`tags: [default]`); this is deliberate,
so a job without tags stays pending instead of running on the default runner. Without nodes in the group such jobs stay pending until
`make <group>-create`. The runners show up in the existing GitLab Runner
Grafana dashboard's `job` dropdown, so they need no monitoring target of their
own. `make destroy` also removes the group VMs. After destroying and recreating run
`make <group>-create` again. Uninstalling a runner
(`./scripts/install-gitlab-runner.sh <flavor> --uninstall`) also removes its
entry in GitLab.

### Airgap runner

`make gitlab-runner-airgap` installs a third runner, tagged `airgap`
(`tags: [airgap]`, no untagged jobs). It is the same runner as the default one,
but in its own namespace (`gitlab-runner-airgap`), on the `airgap` nodes, with
NetworkPolicies that cut its job pods off from the internet.

**Why this way (lab decision).** We looked at replacing Flannel with Cilium,
Calico next to Flannel, and VMs without an internet NIC. For a lab the simplest
thing that works is Talos' built-in switch: since Talos 1.13 Flannel can ship
with [kube-network-policies](https://docs.siderolabs.com/kubernetes-guides/cni/flannel),
enabled by `kubeNetworkPoliciesEnabled: true` in a `KubeFlannelCNIConfig`
document (`TALOS_NETWORK_POLICIES=true`, applied to the control plane by
`make cluster`). It enforces plain Kubernetes NetworkPolicy, so there is no
new CNI and no rebuild-the-world migration. Cilium would only be worth it for
hostname allowlists or flow logs.

What the policy allows (`config/gitlab-runner-airgap-networkpolicy.yaml.tmpl`):

| Pods | Egress allowed |
| --- | --- |
| Job pods | DNS (CoreDNS), GitLab and registry (`NGINX_IP` and ingress-nginx), plus `GITLAB_RUNNER_AIRGAP_ALLOW_CIDRS` |
| Runner manager | DNS, GitLab and registry, Kubernetes API (`6443` on the lab /24) |

Everything else is denied. This is a lab-grade control: it is IP based (no
hostname rules) and the kubelet still pulls job images from the node, which
NetworkPolicy does not cover. A cluster must have flannel's policy support
enabled (`TALOS_NETWORK_POLICIES=true`, the default for new clusters);
otherwise NetworkPolicy objects are accepted but silently not enforced. On a
cluster created earlier, patch the control planes with the `KubeFlannelCNIConfig`
document above and re-apply the flannel manifest (do not use `talosctl
upgrade-k8s`: it would also drop the `lab.home.arpa` CoreDNS forward).

Test it from a job: `git clone` of a GitLab project works, `curl https://example.com`
fails.

### Kubeconfig

`make cluster` writes `cluster/kubeconfig`:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl get nodes
```

`cluster/` contains Talos/Kubernetes secrets and is gitignored.
