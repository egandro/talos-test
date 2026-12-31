# Grafana dashboards

Grafana is installed by `make monitoring` (kube-prometheus-stack) in the
`monitoring` namespace.

| Setting | Value |
| --- | --- |
| URL | <https://grafana.lab.home.arpa> |
| Login | `admin` / `GRAFANA_ADMIN_PASSWORD` |
| Default datasource | `Prometheus` (UID `prometheus`) |
| Datasource URL | `http://kube-prometheus-stack-prometheus.monitoring:9090/` |

Grafana's dashboard sidecar searches **all namespaces** for ConfigMaps labelled
`grafana_dashboard: "1"`. This is why GitLab and other namespaces can ship
dashboards without changing the `kube-prometheus-stack` release.

## Find and import a dashboard

1. Open Grafana and select **Dashboards → New → Import**.
2. Enter the grafana.com dashboard ID, for example `10347`, and select
   **Load**.
3. Select the `Prometheus` datasource.
4. Set the dashboard variables (namespace, job, instance) and select
   **Import**.

Community dashboards are not maintained by this repository. Check the
dashboard's data source and variables before relying on it. Prefer dashboards
whose queries already use `job` and `instance` labels.

### Download dashboard JSON

Use the repository downloader instead of copying the `curl` command from
Grafana:

```bash
./scripts/download-grafana-dashboard.sh <dashboard-id> <output-file> [options]

Options:
  --revision <n>          Download a specific revision (default: latest)
  --datasource-uid <uid>  Replace ${DS_PROMETHEUS} with this datasource UID
```

Examples:

```bash
# Download a dashboard to /tmp
./scripts/download-grafana-dashboard.sh 10347 \
  /tmp/proxmox-monitoring.json

# Download a pinned revision
./scripts/download-grafana-dashboard.sh 10347 /tmp/proxmox.json --revision 5

# Prepare a dashboard for ConfigMap provisioning
./scripts/download-grafana-dashboard.sh 25609 /tmp/gitlab.json \
  --datasource-uid prometheus
```

The same thing through `make`:

```bash
make download-dashboard ID=10347 OUT=/tmp/proxmox-monitoring.json
```

The downloader validates the JSON with `jq` and writes the file atomically. The
raw upstream JSON is downloaded from:

```text
https://grafana.com/api/dashboards/<id>/revisions/<revision>/download
```

For dashboard 10347 that is:

- Dashboard page: <https://grafana.com/grafana/dashboards/10347-proxmox-via-prometheus/>
- Latest JSON: <https://grafana.com/api/dashboards/10347/revisions/latest/download>
- Pinned revision 5: <https://grafana.com/api/dashboards/10347/revisions/5/download>
- Upstream dashboard source: <https://github.com/mittelab/proxmox-via-prometheus-dashboard>

The Proxmox installer downloads the dashboard into `cluster/rendered/` on every
install using the pinned revision, substitutes the datasource placeholder, and
applies the patch for that dashboard ID. No dashboard JSON is stored in the
repository.

### Dashboard patches

Dashboard-specific patches live under:

```text
config/grafana-dashboard-patches/<dashboard-id>/patch.json
```

The installer applies the patch matching `PROXMOX_MONITORING_DASHBOARD_ID`.
For dashboard `10347`:

```text
config/grafana-dashboard-patches/10347/patch.json
```

That patch adds `job="proxmox-monitoring"` to every `pve_*` selector. The job
filter keeps queries working if Prometheus still has older series from a
previous scrape job, which otherwise causes duplicate match groups and empty
guest panels.

A patch is a small JSON file:

```json
{
  "description": "...",
  "source": "https://grafana.com/grafana/dashboards/...",
  "operations": [
    {
      "type": "promql-add-label",
      "metric_prefix": "pve_",
      "label": "job",
      "value": "proxmox-monitoring"
    }
  ]
}
```

To reproduce the dashboard manually:

```bash
./scripts/download-grafana-dashboard.sh 10347 /tmp/proxmox-monitoring.json \
  --revision 5 --datasource-uid prometheus
./scripts/patch-grafana-dashboard.py 10347 /tmp/proxmox-monitoring.json
```

## Provision dashboards as ConfigMaps

To keep a dashboard in the cluster, create a ConfigMap in any namespace with
the `grafana_dashboard: "1"` label:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: gitlab-dashboard
  namespace: monitoring
  labels:
    grafana_dashboard: "1"
data:
  gitlab.json: |-
    { ... dashboard JSON ... }
```

Or from a file:

```bash
kubectl -n monitoring create configmap gitlab-dashboard \
  --from-file=gitlab.json=dashboard.json
kubectl -n monitoring label configmap gitlab-dashboard grafana_dashboard=1
```

The sidecar notices the ConfigMap within a few seconds and reloads Grafana.

### Import placeholder caveat

Dashboards downloaded from grafana.com contain a datasource placeholder such as
`"${DS_PROMETHEUS}"`. The Grafana import UI replaces it, but ConfigMap
provisioning does not. Replace it with the datasource UID before creating the
ConfigMap:

```bash
sed 's/${DS_PROMETHEUS}/prometheus/g' dashboard.json > dashboard-provisioned.json
```

If a provisioned dashboard does not appear, check the sidecar and Grafana logs:

```bash
kubectl -n monitoring logs deploy/kube-prometheus-stack-grafana -c grafana-sc-dashboard
kubectl -n monitoring logs deploy/kube-prometheus-stack-grafana -c grafana
```

## GitLab dashboards

`make gitlab` enables ServiceMonitors and PodMonitors, so Prometheus already
scrapes GitLab. The current jobs are:

| Component | Prometheus job | Kind |
| --- | --- | --- |
| Webservice | `gitlab-webservice-default` | ServiceMonitor |
| GitLab exporter | `gitlab-gitlab-exporter` | ServiceMonitor |
| Gitaly | `gitlab-gitaly` | ServiceMonitor |
| GitLab Shell | `gitlab-gitlab-shell` | ServiceMonitor |
| Registry | `gitlab-registry` | ServiceMonitor |
| Sidekiq | `gitlab/gitlab-sidekiq` | PodMonitor |
| PostgreSQL | `postgresql-metrics` | ServiceMonitor |
| Valkey | `valkey-metrics` | ServiceMonitor |
| Garage | `garage-metrics` | ServiceMonitor |

Verify the targets in Prometheus:

```promql
up{namespace=~"gitlab|postgresql|valkey|garage"}
up{job=~"gitlab.*"}
```

### Provisioned dashboard

`make gitlab` creates the `gitlab/gitlab-dashboard` ConfigMap from
`config/grafana-dashboards/gitlab.json`. Grafana shows it as **GitLab**.

The dashboard uses the metrics that this chart actually exports:

- GitLab scrape health
- Rails request rate and webservice p95 latency
- HTTP responses by status
- Sidekiq queue size and execution errors
- Gitaly gRPC responses
- Registry requests
- PostgreSQL connections and commits
- Valkey memory and command rate
- GitLab pod CPU and memory

No manual import is needed. To update it, rerun `make gitlab` or re-apply the
ConfigMap.

### Community alternatives

**25609 GitLab Operations — Community** is a broader dashboard, but it expects
Workhorse metrics that this chart does not export:

<https://grafana.com/grafana/dashboards/25609-gitlab-operations-community/>

If you import it manually, use:

| Variable | Value |
| --- | --- |
| `namespace` | `gitlab` |
| `webservice_job` | `gitlab-webservice-default` |
| `registry_job` | `gitlab-registry` |
| `gitaly_job` | `gitlab-gitaly` |
| `postgres_job` | `postgresql-metrics` |
| `postgres_databases` | `gitlabhq_production` |

Caveats:

- The dashboard's automatic `webservice_job` query expects
  `gitlab_workhorse_http_requests_total`. The GitLab chart does not currently
  export that metric, so set the variable manually if it is empty.
- Some Workhorse panels and SLO panels may be empty for the same reason.
- The Loki datasource is optional; panels that depend on Loki stay empty.

**22570 GitLab Omnibus** is older and built for Omnibus job names such as
`gitlab-unicorn`. It does not fit the Kubernetes chart well.

<https://grafana.com/grafana/dashboards/22570-gitlab-omnibus/>

GitLab does not ship a maintained Grafana dashboard in the Helm chart anymore.
The old `gitlab-org/grafana-dashboards` repository is archived. GitLab's
monitoring documentation describes the metrics and exporters:

- <https://docs.gitlab.com/administration/monitoring/prometheus/>
- <https://docs.gitlab.com/administration/monitoring/performance/grafana_configuration/>

## GitLab Runner dashboards

GitLab Runner is **not installed** by the current GitLab release
(`gitlab-runner.install: false`). The runner must be installed separately with
its Prometheus metrics and a ServiceMonitor or PodMonitor enabled before a
runner dashboard has any data.

The Runner Helm chart needs at least:

```yaml
metrics:
  enabled: true
  serviceMonitor:
    enabled: true
service:
  enabled: true
```

The metrics server listens on port `9252` and serves `/metrics`. If the chart
version does not create a ServiceMonitor, create a PodMonitor for the runner
pods instead:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: gitlab-runner
  namespace: gitlab-runner
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: runner
  namespaceSelector:
    matchNames:
      - gitlab-runner
  podMetricsEndpoints:
    - port: metrics
      interval: 10s
      path: /metrics
```

Verify scraping:

```promql
gitlab_runner_version_info
```

Then import **21662 GitLab Runner**:

<https://grafana.com/grafana/dashboards/21662-gitlab-runner/>

The dashboard uses a `job` variable. Select the job that contains
`gitlab_runner_version_info`, normally the runner Helm release's job.
**14016 Gitlab Runner Metrics** is an alternative, but it expects an `app`
label and may need edits.

Runner metrics documentation:

<https://docs.gitlab.com/runner/monitoring/>

## Proxmox cluster dashboard

Proxmox VE has no built-in Prometheus endpoint for these metrics. The
recommended setup is:

```text
pve1/pve2/pve3 API (172.16.173.11-13:8006)
        |
        v
proxmox-monitoring (monitoring namespace)
        |
        v
Prometheus -> Grafana "Proxmox via Prometheus"
```

### Install

```bash
make proxmox-monitoring
```

This runs `scripts/install-proxmox-monitoring.sh`. The script:

1. Connects to `PVE_HOST` (`pve1.lab.home.arpa`) over SSH as `root`.
2. Creates a read-only PVE user `prometheus@pve` with the `PVEAuditor` role on
   `/` if it does not exist.
3. Creates the API token `prometheus@pve!proxmox-monitoring` and stores it in
   the `monitoring/proxmox-monitoring` Secret.
4. Deploys `prompve/prometheus-pve-exporter` as the `proxmox-monitoring`
   Deployment and Service and adds a `ScrapeConfig`.
5. Downloads and provisions Grafana dashboard **10347 Proxmox via Prometheus**.

The token is created with `pveum` over SSH because that is the only step that
needs Proxmox root privileges. The exporter itself talks to the PVE API with
the token. No Proxmox password is stored in Kubernetes or in this repository.

The equivalent manual token commands are:

```bash
ssh root@pve1.lab.home.arpa

pveum user add prometheus@pve --comment 'Proxmox monitoring (prometheus-pve-exporter)'
pveum acl modify / --users prometheus@pve --roles PVEAuditor
pveum user token add prometheus@pve proxmox-monitoring --privsep 0 --output-format json
# copy the value from the JSON output
```

If you create the token manually, set it in `.env` and rerun
`make proxmox-monitoring`:

```bash
PROXMOX_MONITORING_TOKEN_VALUE=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
```

`.env` is gitignored. The script reuses the token from the existing Secret on
later runs, so it does not rotate the token every time. When the script creates
or rotates a token, it also updates `PROXMOX_MONITORING_TOKEN_VALUE` in `.env`.

If you rotate the token with `proxmox-docker-testing`'s `make proxmox-monitoring-token`,
update `PROXMOX_MONITORING_TOKEN_VALUE` in `.env` and rerun
`make proxmox-monitoring`.

### Addresses and TLS

The exporter targets the `vmbr1` addresses, not the lab hostnames:

```text
172.16.173.11  pve1
172.16.173.12  pve2
172.16.173.13  pve3
```

Inside Kubernetes, `pve1.lab.home.arpa` resolves to the Docker-internal
`172.18.0.x` address, not to `172.16.173.11`. The PVE certificate is the lab
wildcard `*.lab.home.arpa`, so HTTPS verification against an IP address would
also fail. The default is therefore `PROXMOX_MONITORING_VERIFY_SSL=false` for this
lab.

The targets can be changed in `.env`:

```bash
PROXMOX_MONITORING_TARGETS="172.16.173.11 172.16.173.12 172.16.173.13"
```

### Verify

```bash
kubectl -n monitoring get deploy,service,scrapeconfig proxmox-monitoring
kubectl -n monitoring get configmap proxmox-monitoring-dashboard

kubectl -n monitoring port-forward service/proxmox-monitoring 9221:9221
```

In another shell:

```bash
curl -s 'http://127.0.0.1:9221/pve?target=172.16.173.11&cluster=1&node=1' |
  grep '^pve_up'
```

In Prometheus:

```promql
up{job="proxmox-monitoring"}
pve_node_info
pve_up
```

In Grafana, open **Dashboards → Proxmox via Prometheus** and select an
`instance` (`172.16.173.11`, `172.16.173.12` or `172.16.173.13`).

### Caveats

- The dashboard is per `instance`. Each PVE node is scraped with
  `cluster=1&node=1`, so cluster-level metrics are present once per instance.
  This is acceptable for the small lab and keeps every node's guest view
  complete.
- The installer applies
  `config/grafana-dashboard-patches/10347/patch.json`, which adds
  `job="proxmox-monitoring"` to the dashboard queries. This prevents duplicate
  match groups if Prometheus still contains samples from an older scrape job
  name, which would otherwise make guest panels show **No data**.
- `PVEAuditor` is read-only but can still see guest names and configuration.
  Keep the exporter endpoint internal to the cluster.
- The dashboard JSON is downloaded from Grafana dashboard 10347, revision 5,
  during installation:
  <https://grafana.com/grafana/dashboards/10347-proxmox-via-prometheus/>

### Rotate the token

```bash
./scripts/install-proxmox-monitoring.sh --rotate-token
```

The script removes and recreates `prometheus@pve!proxmox-monitoring`, updates
the Secret, writes the new value to `.env` and restarts the exporter.

### Uninstall

```bash
./scripts/install-proxmox-monitoring.sh --uninstall
```

This removes the Kubernetes resources and dashboard. The PVE user and token are
left in place; the script prints the `pveum` commands to remove them too.
