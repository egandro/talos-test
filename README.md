# Talos test cluster

Scripts for a CAPMOX-based Talos Kubernetes cluster on the Proxmox test lab.

## Setup

Copy `env.sample` to `.env` and adjust it.

## Known bugs

### CAPMOX v0.9.2 VM deletion on Proxmox >= 9.2.31

CAPMOX v0.9.2 pins `go-proxmox v0.8.2`. Its `Cluster.CheckID` only treats the
old Proxmox error `VM <id> already exists` as "VMID in use"; Proxmox 9.2.31+
returns `guest ID <id> is already in use`, so CAPMOX aborts VM deletion and the
`ProxmoxMachine` finalizer sticks. Any CAPI rollout or scale-down that deletes
a VM stalls.

Bootstrap therefore overrides the controller image with a build of CAPMOX
PR #978 (`go-proxmox v0.12.0`) via `CAPMOX_IMAGE`:

```bash
CAPMOX_IMAGE=172.16.10.250:5000/cluster-api-provider-proxmox:fix-972-nodetpl
```

The image is served by the local TLS registry container `capmox-bugfix-registry` on
`pve-cluster_vmbr1` (`172.16.10.250:5000`); `kind.sh` and
`render-manifests.py` configure containerd/Talos TLS trust for it. The image
also includes the node-aware `templateSelector` patch: each PVE node has a
local template (`pve1=9001 pve2=9002 pve3=9003`) and CAPMOX selects the
template matching the target node (Proxmox cannot clone a shared-storage
template directly to non-shared local storage on another node via the API).

Remove the `CAPMOX_IMAGE` override (and the local registry/containerd registry
TLS configuration) and bump `CAPMOX_VERSION` once CAPMOX ships a release that
includes the `go-proxmox v0.12.0` fix.

## Installation via CAPMOX

```bash
make pve-token            # create capmox@pve API token and ACLs, write credentials to .env
make create-templates # import Talos NoCloud image; create one template per PVE node (9001/9002/9003)
make templates-status # show templates/image/pool info

# bootstrap the workload cluster with a temporary kind cluster
make bootstrap        # create kind cluster and install CAPMOX/Talos CAPI providers
make talos-cluster          # apply manifests, wait for the workload cluster, save kubeconfig/talosconfig
make talos-ingress-nodes    # add dedicated office/public ingress workers (2 per plane)
make bootstrap-status # optional bootstrap kind status
make talos-pivot            # install providers in Talos and pivot management
make talos-cluster-status   # optional workload cluster status (after pivot)
make bootstrap-delete # remove kind after verifying the pivot
```

`make destroy` destroys CAPMOX VMs but not the base template; remove the
template and downloaded image with `make destroy-templates`. `make stop` and
`make templates-status` are available too.

See [`capmox-bootstrap/README.md`](capmox-bootstrap/README.md) for details, and
[`docs/capi.md`](docs/capi.md) for CAPI worker failure/replacement behavior
(`MachineHealthCheck`, scaling, pod rescheduling).

CAPMOX uses one Talos template per PVE node on that node's local storage
(`TALOS_TEMPLATE_VMIDS="pve1=9001 pve2=9002 pve3=9003"`,
`TALOS_TEMPLATE_STORAGE=local-zfs`), all in pool `TALOS_TEMPLATE_POOL`
(templates) with the same tags. Proxmox's clone API cannot clone a
shared-storage template directly to non-shared local storage on another node,
so each node has its own template and the patched CAPMOX image selects the
template matching the target node (`templateSelector`). VM boot disks clone to
that same node-local `local-zfs` (`CAPMOX_MACHINE_STORAGE`). The templates are
built from the Talos NoCloud qemu-guest-agent image, use `serial0: socket` with
default VGA, and are tagged `capi,talos,template,qemu` (override with
`TALOS_TEMPLATE_TAGS`).
Remove it with `make destroy-templates`.

`make talos-cluster` exits early if the cluster is already healthy.

## Kubeconfig

`make talos-cluster` writes `cluster/kubeconfig`:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl get nodes
```

`cluster/` contains Talos/Kubernetes secrets and is gitignored.

## Network

Five-plane lab network; see [`docs/network-vision.md`](docs/network-vision.md)
and `../proxmox-docker-testing/doc/network.md`.

| Bridge | Plane | Talos / CAPMOX pool |
| --- | --- | --- |
| `vmbr0` | NAT egress | `172.30.0.40-99` |
| `vmbr1` | management | `172.16.10.40-99` (API VIP `172.16.10.30`) |
| `vmbr2` | fabric (Flannel `eth2`) | `172.16.20.40-99` |
| `vmbr3` | office/private | office ingress nodes `172.16.30.40-99` |
| `vmbr4` | public/DMZ | public ingress nodes `172.16.40.40-99` |

All nodes have `net0` NAT + `net1` management + `net2` fabric. Dedicated
office ingress workers add `net3` (`vmbr3`); dedicated public ingress workers
add `net4` (`vmbr4`); two of each are pinned to separate Proxmox hosts by
`make talos-ingress-nodes`.

MetalLB and ingress-nginx are split per plane:

| Plane | MetalLB VIPs | Ingress controller / class |
| --- | --- | --- |
| management | `172.16.10.200-249` on `vmbr1` (`eth1`) | `management-ingress` (regular workers) |
| office | `172.16.30.200-249` on `vmbr3` (`eth3`) | `office-ingress` (office nodes) |
| public | `172.16.40.200-249` on `vmbr4` (`eth3`) | `public-ingress` (public nodes) |

Internal lab apps (GitLab, registry, monitoring, Artifact Keeper, Garage S3)
use the office ingress `172.16.30.200`; the public nginx demo uses
`172.16.40.200`. See [`docs/metallb.md`](docs/metallb.md).

### DNS

Technitium in `proxmox-docker-testing` serves the lab records (see
`../proxmox-docker-testing/doc/technitium.md` for the host `/etc/hosts` block):

```text
172.16.10.30  talos-api.lab.home.arpa
172.16.30.200 grafana.lab.home.arpa
172.16.30.200 prometheus.lab.home.arpa
172.16.30.200 alertmanager.lab.home.arpa
172.16.30.200 gitlab.lab.home.arpa
172.16.30.200 registry.lab.home.arpa
172.16.30.200 valkey.lab.home.arpa
172.16.30.200 postgres.lab.home.arpa
172.16.30.200 artifacts.lab.home.arpa
172.16.30.21  garage.lab.home.arpa
172.16.30.201 cnpg-rw.lab.home.arpa
172.16.30.202 cnpg-ro.lab.home.arpa
172.16.30.203 valkey-ha.lab.home.arpa
172.16.40.200 nginx.lab.home.arpa
172.16.10.16  ca.lab.home.arpa
```

For workstation access, add the same lines to `/etc/hosts` (or point the
workstation at Technitium `172.16.10.10`).

Use `https://172.16.10.30:6443` or `https://talos-api.lab.home.arpa:6443`.
Use the individual node IPs with `talosctl`, not the VIP. See
[`docs/talos.md`](docs/talos.md) for node access (no SSH; `talosctl -n <ip>`,
`kubectl debug node/...`, Proxmox console).

### Node DNS and the lab names (image pulls)

Image pulls are done by the node's container runtime, which uses the **node's own DNS**, not
CoreDNS. The nodes get their DNS server from DHCP (`172.30.0.1`), and that server does not know
`*.lab.home.arpa`, so a pull from `registry.lab.home.arpa` (GitLab registry) or `artifacts.lab.home.arpa`
failed with `lookup ... on 127.0.0.53:53: no such host`, even though pods resolve the names (CoreDNS
forwards to the lab Technitium DNS). The GitLab registry had the same problem.

`make lab-hosts` is the workaround: it adds Talos `machine.network.extraHostEntries`
(the node's `/etc/hosts`) on all nodes, no reboot, mapping `OFFICE_INGRESS_IP` (`172.16.30.200`) to
the GitLab, registry and Artifact Keeper host names. `make cluster-use-gitlab-registry` and
`make cluster-use-ak-registry` run it itself. Notes:

- The entries must follow `OFFICE_INGRESS_IP`; rerun the target if the office ingress address
  changes. Re-running is safe: names a node already has are skipped (Talos appends list entries, so
  earlier versions piled up duplicates; they are harmless). More names go in `.env`:
  `LAB_EXTRA_HOST_ALIASES="a.lab.home.arpa"` (names for `OFFICE_INGRESS_IP`) and
  `LAB_EXTRA_HOST_ENTRIES="172.16.10.50 nas.lab.home.arpa;10.0.0.5 x y"` (other IPs), see `env.sample`.
- `./scripts/lab-hosts.sh --uninstall` removes the whole `extraHostEntries` list.
- The proper fix is a DNS server for the nodes that knows the lab names (for example Technitium on
  `172.16.10.10`, which also forwards public names) set in the machine config
  (`machine.network.nameservers`) or handed out by DHCP.
- Check on a node: `talosctl -e <cp-ip> -n <node-ip> read /etc/hosts`.
- The GitLab registry keeps its data in Garage and by default redirects pulls to Garage's in-cluster
  address, which the nodes cannot resolve either. `registry.storage.redirect.disable: true` in
  `config/gitlab-values.yaml.tmpl` makes the registry stream the layers itself.

## PVE node maintenance

To reboot or upgrade a Proxmox node (for example `pve3`) safely:

```bash
make pve-talos-drain NODE=pve3    # exclude from CAPMOX, drain workers, shut down Talos nodes
# check maintenance status:
make pve-talos-status NODE=pve3   # allowedNodes, PVE reachability, nodes Ready/cordoned
# reboot/upgrade the PVE node
make pve-talos-undrain NODE=pve3  # wait for nodes Ready, uncordon, restore CAPMOX allowedNodes
```

`pve-talos-drain` patches the CAPMOX `ProxmoxCluster` `allowedNodes` to exclude the
node, drains non-control-plane Talos workers, and gracefully shuts down the
Talos nodes on it. `pve-talos-undrain` waits for the Proxmox node and its Talos
nodes to return, uncordons workers, and re-adds the node to `allowedNodes`.
Other control-plane/worker nodes and CephFS volumes keep running; local-zfs
VM disks/PVCs on the maintained node are unavailable until it returns. Do not
delete the CAPI `Machine`/`ProxmoxMachine`s just to reboot the node.

## Cluster upgrades (tuppr)

```bash
make tuppr        # install the tuppr controller in system-upgrade
# 1. upgrade Talos OS in place first:
make tuppr-talos TUPPR_TALOS_VERSION=v1.15.0
make tuppr-status  # wait until TalosUpgrade Completed
# download new Talos image if needed and rebuild per-node templates 9001/9002/9003:
make create-templates TALOS_VERSION=v1.15.0 FORCE=1
# 2. upgrade existing Kubernetes in place:
make tuppr-k8s TUPPR_KUBERNETES_VERSION=v1.37.4
make tuppr-status  # wait until Completed and all node kubelets are v1.37.4
# 3. set the version for future/replacement nodes (no rollout):
make set-capi-k8s-version CAPI_KUBERNETES_VERSION=v1.37.4
# only if a node was replaced during step 2 and is still on the old kubelet:
make tuppr-k8s TUPPR_KUBERNETES_VERSION=v1.37.4
make tuppr-status  # wait until Completed and all node kubelets are v1.37.4
make tuppr-remove
```

- `make tuppr-k8s` upgrades the existing nodes in place (`KubernetesUpgrade`).
- `make set-capi-k8s-version CAPI_KUBERNETES_VERSION=...` updates the CAPI
  `MachineDeployment`/`TalosControlPlane` desired version with `OnDelete` rollout
  strategy: existing nodes are **not** recreated, while future and replacement
  nodes bootstrap with that version.
- Upgrade Talos OS first, then Kubernetes in place, and wait for both to complete
  before changing the CAPI version. That keeps any node respawned during the
  upgrade compatible with the still-old control plane (a new node must not run a
  newer kubelet than kube-apiserver).
  After `set-capi-k8s-version`, replacement nodes come up directly on the new
  version; if a node respawned during step 2 is still on the old kubelet, run
  `tuppr-k8s` a second time to catch it.
- `set-capi-k8s-version` waits for no CAPI rollout and does not delete VMs.
- A previously `Failed` upgrade CR is recreated on the next `make tuppr-k8s` /
  `make tuppr-talos`. `tuppr-k8s`/`tuppr-talos` still refuse to start while a
  CAPI rollout or unhealthy Machine is in progress.

Talos upgrades use the same split: `make tuppr-talos` upgrades existing nodes;
rebuild all per-node templates with `make create-templates TALOS_VERSION=<target> FORCE=1`
so future nodes start with the new Talos version. For new clusters, set the
Kubernetes/Talos versions in `.env`/manifests.

Requires `kubernetesTalosAPIAccess` (`os:admin`, namespace `system-upgrade`) on
control-plane machines; new CAPMOX clusters get it automatically. See
[`docs/tuppr.md`](docs/tuppr.md) for prerequisites (including existing-cluster
machine-config patching), watching rollouts, and versioning notes.

## Lab payloads

Install after the cluster exists (`cluster/kubeconfig`):

Storage (`cephfs-token` + `cephfs-csi`) is installed **before** `cert-manager`; the
Makefile `all` target follows this order.

```bash
make cephfs-token  # CephX user/key + cephfs-secret (ceph-csi)
make cephfs-csi    # ceph-csi CephFS driver + default StorageClass cephfs
make proxmox-csi   # optional Proxmox CSI plugin + local-zfs StorageClass
make metallb       # MetalLB L2 pools for management/office/public
make cert-manager  # reuse clusterctl cert-manager + create step-ca ACME issuers
make ingress       # install management-ingress (+ office/public when nodes exist)
make nginx-demo    # deploy the public demo at nginx.lab.home.arpa
make monitoring    # install Prometheus, Grafana and Alertmanager via Helm
make proxmox-monitoring # Proxmox VE exporter, scrape config and Grafana dashboard
make metrics-server # install metrics-server for kubectl top / HPA
```

See the sections below for details on each component.

## Gitlab Payloads

```bash
make postgresql    # MINI PostgreSQL for GitLab
make valkey        # MINI Valkey for GitLab
make garage        # MINI Garage S3 storage for GitLab
make garage-token  # print the Garage web admin token
make gitlab        # install GitLab CE and its container registry
make gitlab-admin  # create the labadmin GitLab admin user
make gitlab-monitoring
make gitlab-runner            # default GitLab Runner (tag: default)
make gitlab-runner-monitoring # GitLab Runner Grafana dashboard
make gitlab-runner-queue-monitoring # pending/tagged CI job exporter + dashboards
make gitlab-runner-airgap     # airgap runner + NetworkPolicy (existing workers)
```

## TLS

`clusterctl init` already installs cert-manager (non-Helm, tied to the CAPI
version). `make cert-manager` reuses that installation instead of fighting its
Helm ownership, creates the `step-ca-acme`, `step-ca-acme-public` and
`step-ca-acme-management` ClusterIssuers, adds the `acme` provisioner to
step-ca if it is missing (using `STEPCA_PASSWORD` from `.env`), and forwards
`lab.home.arpa` DNS lookups to Technitium. It only installs
cert-manager via Helm if none exists; keep `CERT_MANAGER_VERSION` aligned with
CAPI's bundled cert-manager version.

`make ingress` installs the ingress-nginx controllers per plane:
`management-ingress` at `172.16.10.200` (regular workers), `office-ingress` at
`172.16.30.200` on `ingress-plane=office` nodes, and `public-ingress` at
`172.16.40.200` on `ingress-plane=public` nodes. Office/public controllers are
skipped when no matching ingress nodes exist (`make talos-ingress-nodes`).
`make nginx-demo` deploys the public demo at `https://nginx.lab.home.arpa`
(`172.16.40.200`, class `public-ingress`) with a certificate from step-ca
(`nginx-demo-tls`).

## Monitoring

`make monitoring` installs [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack)
(Prometheus, Grafana, Alertmanager, node-exporter, kube-state-metrics) into the
`monitoring` namespace.

All UIs share the office-ingress address `172.16.30.200`:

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

Payload PVCs use `WORKLOAD_STORAGE_CLASS` (default `cephfs` — the CephFS CSI
StorageClass installed by `make cephfs-csi`). The script only installs
`local-path-provisioner` as a fallback default if no default StorageClass
exists; local-path is node-local and not recommended for persistent data.
Prometheus keeps 3 days / 5 GiB in a 10 Gi volume, Grafana uses 2 Gi and
Alertmanager 1 Gi. GitLab's Gitaly/database volumes use the same class, while
GitLab objects live in Garage.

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
`172.16.10.11–13`.

`make garage-cluster-monitoring` scrapes the external Garage S3 cluster from
`proxmox-docker-testing` (`172.16.20.31–39:3903/metrics`, job `garage`, bearer
token from `GARAGE_METRICS_TOKEN` or
`../proxmox-docker-testing/storage/garage/secrets.env`) via ScrapeConfig
`monitoring/garage`, and provisions the official **Garage** Grafana dashboard
(v2.6.0, downloaded and patched). Remove it with
`make garage-cluster-monitoring-remove`.

Talos runs the control plane components on localhost, so the
`kubeControllerManager`, `kubeScheduler`, `kubeProxy` and `kubeEtcd` scrape
targets are disabled. Nodes, kubelet/cAdvisor, kube-state-metrics,
node-exporter, the API server and CoreDNS are monitored. Etcd metrics can be
enabled later with a Talos machine-config patch that exposes port `2381`.

Remove the stack with:

```bash
./scripts/install-monitoring.sh --uninstall
```

`make metrics-server` installs metrics-server for `kubectl top`, the GitLab HPAs
and Freelens pod metrics.

## Storage

### CephFS CSI (`cephfs`, default)

```bash
make cephfs-token  # CephX user kubernetes + cephfs-secret (ROTATE=1, DELETE=1)
make cephfs-csi    # ceph-csi CephFS driver + default StorageClass cephfs
```

`cephfs` becomes the default StorageClass (`provisioner: cephfs.csi.ceph.com`,
dynamic subvolumes on CephFS `cephfs`, `WORKLOAD_STORAGE_CLASS=cephfs` for all
payloads). The CephFS data is mounted directly by ceph-csi on the same CephFS
volume Proxmox uses for its `cephfs` storage (bypassing the Proxmox UI/storage
API). Remove with `make cephfs-csi-remove`; `make cephfs-token DELETE=1` removes
the CephX user and Secret. See [`docs/ceph.md`](docs/ceph.md) for static PV,
dynamic StorageClass, placement details, and coexistence notes.

### MetalLB

`make metallb` installs MetalLB and the L2 pools for management (`vmbr1`),
office (`vmbr3`) and public (`vmbr4`); `make metallb-remove` removes it. Needs
no cert-manager and must run before `make ingress`. See
[`docs/metallb.md`](docs/metallb.md).

### Proxmox CSI storage (`local-zfs`, optional)

Not the default when CephFS CSI is used; install for Proxmox `ceph` VM-disk
PVCs alongside CephFS.

Installs the [Proxmox CSI plugin](https://github.com/sergelogvinov/proxmox-csi-plugin)
and creates a StorageClass named `local-zfs` backed by Proxmox storage `ceph`.
After the cluster exists this only uses `cluster/kubeconfig` (no SSH to Proxmox):
it reuses `PROXMOX_URL`/`PROXMOX_TOKEN`/`PROXMOX_SECRET` from `.env`, labels the
nodes for the `lab` region (and CAPMOX Proxmox zones), and installs the chart.

```bash
make proxmox-csi       # install CSI plugin + local-zfs StorageClass
make proxmox-csi-test  # deploy tiny nginx hello-world on a 1Gi local-zfs PVC
```

The test creates namespace `local-zfs-test` with a 1Gi PVC (`hello-data`), a
small nginx deployment and a ClusterIP service. The file served is written by
an init container to `/usr/share/nginx/html/index.html` on the PVC.

Check it:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl -n local-zfs-test get pvc,pods,svc
kubectl -n local-zfs-test port-forward svc/local-zfs-test 8080:80
# in another terminal:
curl http://localhost:8080
```

A PVC on `local-zfs` becomes a disk image on the Proxmox `ceph` storage,
formatted and attached to the node's VM; anything written to the mount is stored
there and persists across pod restarts. The StorageClass has
`reclaimPolicy: Delete`, so deleting the PVC deletes the Proxmox disk.
New volumes default to `storageFormat: qcow2`, `ssd: "true"` and `discard: "on"`
(override with `PROXMOX_CSI_STORAGE_FORMAT`, `PROXMOX_CSI_SSD`,
`PROXMOX_CSI_DISCARD`). Existing volumes keep their original format/settings.

Remove the test and its volume:

```bash
make proxmox-csi-test-remove
# equivalent:
kubectl delete namespace local-zfs-test
```

Remove the CSI plugin and StorageClass (the Proxmox token/user is kept):

```bash
make proxmox-csi-remove
```

Settings are in `env.sample` (`PROXMOX_CSI_VERSION`, `PROXMOX_CSI_STORAGE`,
`PROXMOX_CSI_STORAGE_CLASS`, `PROXMOX_CSI_TEST_PVC_SIZE`, ...).
The existing CAPMOX API token has the CSI permissions for VMs in pool `capi` and
storage `ceph`; for VMs outside that pool grant the CSI token
`VM.Audit`/`VM.Config.Disk` on those VMs (or use a dedicated
`kubernetes-csi@pve` token with the `CSI` role).

Local-storage test (spawns a node on `pve2`, pins a `local` StorageClass and
nginx to `pve2`, removes both on teardown):

```bash
make pve2-local-test         # spawn node + StorageClass + nginx test
make pve2-local-test-remove  # remove nginx/PVC/disk + StorageClass + node
```

See [`docs/proxmox-csi.md`](docs/proxmox-csi.md) for full details on the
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

Root login uses `GITLAB_ROOT_PASSWORD`. GitLab rejects `root` as a password
(minimum 8 characters), so `env.sample` uses `LabGit2026!`; generate a real one
with `openssl rand -base64 24`.

See [`docs/gitlab.md`](docs/gitlab.md) for install order, credentials,
OpenSSL commands, monitoring and resource notes.

`make gitlab` also creates the **GitLab** Grafana dashboard ConfigMap from
`config/grafana-dashboards/gitlab.json`.

See [`docs/gitlab-runner-tests.md`](docs/gitlab-runner-tests.md) for the
`airgap` GitLab Runner test flavor on existing workers with NetworkPolicy.

### GitLab uninstall

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"

# Runners first (deregisters them from GitLab while GitLab is still up)
./scripts/install-gitlab-runner.sh default --uninstall
./scripts/install-gitlab-runner.sh airgap --uninstall
make gitlab-runner-queue-monitoring-remove
./scripts/install-gitlab-runner-monitoring.sh --uninstall

# GitLab and its registry/monitoring bits
./scripts/install-gitlab-monitoring.sh --uninstall
./scripts/install-gitlab-registry-auth.sh --uninstall
./scripts/install-gitlab.sh --uninstall
make glab-logout

# Leftover runner namespaces (install-gitlab.sh removes "gitlab")
kubectl delete namespace gitlab-runner gitlab-runner-airgap --ignore-not-found

# Optional: GitLab-only dependencies
./scripts/install-valkey.sh --uninstall
./scripts/install-postgresql.sh --uninstall
./scripts/install-garage.sh --uninstall
kubectl delete namespace valkey postgresql --ignore-not-found
```

`install-gitlab.sh --uninstall` deletes the `gitlab` namespace including its
PVCs; PostgreSQL, Valkey, Garage and the monitoring stack are only removed if
you run the optional steps. Registry auth/CA patches written to the Talos nodes
by `cluster-use-gitlab-registry` are not reverted automatically.

## Artifact Keeper

`make artifact-keeper` installs [Artifact Keeper](https://github.com/artifact-keeper/artifact-keeper)
with its Helm chart (`make artifact-keeper-remove` uninstalls it). It is not part of `make all`.
See [`docs/artifact-keeper.md`](docs/artifact-keeper.md) for DNS, the admin user and installing
the `ak` CLI on Debian, Alpine and Arch. `make ak-login` / `make ak-logout` log the local `ak` CLI
in and out, and `make cluster-use-ak-registry` makes the cluster pull images from its registry.
