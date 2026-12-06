# Talos test cluster

Scripts for a Talos Kubernetes cluster on the Proxmox test lab.

## Setup

Copy `env.sample` to `.env` and adjust it.

## Workflow

```bash
make iso       # download the Talos ISO into the shared storage
make vms       # create talos-control0/1 and talos-node0/1/2
make cluster   # install Talos, bootstrap Kubernetes, configure MetalLB
make info-vms  # show each VM and its vmbr1 IP
make cert-manager  # install cert-manager with the step-ca ACME issuer
make nginx         # install ingress-nginx + a demo site with a step-ca cert
make monitoring    # install Prometheus, Grafana and Alertmanager via Helm
make proxmox-monitoring # Proxmox VE exporter, scrape config and Grafana dashboard
make metrics-server # install metrics-server for kubectl top / HPA
make postgresql    # external PostgreSQL for GitLab
make valkey        # external Valkey for GitLab
make garage        # external Garage S3 storage for GitLab
make garage-token  # print the Garage web admin token
make gitlab        # install GitLab CE and its container registry
```

`make destroy-vms` removes all `talos-*` VMs unconditionally.
`make destroy-cluster` also removes `cluster/` (Talos secrets and kubeconfig).
`make rebuild` runs `destroy-cluster` followed by `cluster`.
`make cluster` exits early if the cluster is already healthy.

## Network

`vmbr1` is `10.50.0.0/24`. The lab address map is in
`../proxmox-docker-testing/doc/network.md`.

Cluster-specific addresses:

- API VIP: `10.50.0.30`
- MetalLB pool: `10.50.0.222–224`
- Talos node addresses: DHCP `10.50.0.100–199`

The API VIP and MetalLB IPs float on `vmbr1` (`ens19`). Talos's built-in
Flannel CNI is used automatically; no extra CNI install is needed.

### DNS

The lab dnsmasq serves static records from
`../proxmox-docker-testing/dnsmasq/hosts.d/` and reloads them live via
`--hostsdir`. Add the cluster names to that directory, for example in
`extra.hosts`:

```text
10.50.0.30  talos-api.lab.home.arpa
10.50.0.222 nginx.lab.home.arpa
10.50.0.222 grafana.lab.home.arpa
10.50.0.222 prometheus.lab.home.arpa
10.50.0.222 alertmanager.lab.home.arpa
10.50.0.222 gitlab.lab.home.arpa
10.50.0.222 registry.lab.home.arpa
10.50.0.222 valkey.lab.home.arpa
10.50.0.222 postgres.lab.home.arpa
10.50.0.222 garage.lab.home.arpa
10.50.0.222 garage-admin.lab.home.arpa
10.50.0.16  ca.lab.home.arpa
```

For workstation access, add the same lines to `/etc/hosts` (or point the
workstation at the lab DNS `10.50.0.10`).

Use `https://10.50.0.30:6443` or `https://talos-api.lab.home.arpa:6443`.
Use the individual node IPs with `talosctl`, not the VIP.

## TLS

`make cert-manager` installs cert-manager and creates the `step-ca-acme`
ClusterIssuer. It also adds the `acme` provisioner to step-ca if it is missing
(using `STEPCA_PASSWORD` from `.env`) and forwards `lab.home.arpa` DNS lookups
to the lab dnsmasq.

`make nginx` installs ingress-nginx with its LoadBalancer pinned to
`10.50.0.222` and deploys a demo nginx at `https://nginx.lab.home.arpa` with a
certificate from step-ca (`nginx-demo-tls`).

## Monitoring

`make monitoring` installs [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack)
(Prometheus, Grafana, Alertmanager, node-exporter, kube-state-metrics) into the
`monitoring` namespace.

All UIs share the ingress-nginx address `10.50.0.222`:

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

See [`docs/grafana.md`](docs/grafana.md) for importing and provisioning
dashboards, the GitLab and GitLab Runner dashboard recommendations, and the
Proxmox cluster dashboard.

`make proxmox-monitoring` installs `prometheus-pve-exporter` as the
`proxmox-monitoring` workload, creates the read-only
`prometheus@pve!proxmox-monitoring` API token, and downloads and provisions the
**Proxmox via Prometheus** dashboard. It targets the PVE `vmbr1` addresses
`10.50.0.11–13`.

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

### Kubeconfig

`make cluster` writes `cluster/kubeconfig`:

```bash
export KUBECONFIG="$PWD/cluster/kubeconfig"
kubectl get nodes
```

`cluster/` contains Talos/Kubernetes secrets and is gitignored.
