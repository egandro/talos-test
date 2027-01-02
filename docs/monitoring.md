# Monitoring

`make monitoring` installs `kube-prometheus-stack` (Prometheus, Grafana,
Alertmanager, node-exporter and kube-state-metrics) into the `monitoring`
namespace. Payload PVCs use `WORKLOAD_STORAGE_CLASS` (default `cephfs`, installed by
`make cephfs-csi`); `local-path-provisioner` is only installed as a fallback
default if the cluster has no default StorageClass.

All UIs use the office-ingress LoadBalancer on `vmbr3`:
`172.16.30.200`.

## Endpoints and default credentials

| Endpoint | URL | Authentication |
| --- | --- | --- |
| Grafana | <https://grafana.lab.home.arpa> | `admin` / `GRAFANA_ADMIN_PASSWORD` |
| Prometheus | <https://prometheus.lab.home.arpa> | none |
| Alertmanager | <https://alertmanager.lab.home.arpa> | none |

Grafana's default password is **`changeme`** (`GRAFANA_ADMIN_PASSWORD` in
`env.sample` and the script default). The current value is in `.env`.

Prometheus and Alertmanager have no login: anyone who can reach
`172.16.30.200` can open them. They are only exposed on the private/office network.
Add ingress basic-auth later if the lab network is not trusted.

To change the Grafana password, update `GRAFANA_ADMIN_PASSWORD` in `.env` and
run `make monitoring` again. The script detects the changed secret and restarts
Grafana so it picks up the new password.

## DNS

The hostnames must exist before `make monitoring` runs, because step-ca uses
them for the ACME HTTP-01 challenge. All three point at the ingress address.

`/etc/hosts` on the workstation / Technitium records in
`../proxmox-docker-testing/config/technitium.json`:

```text
172.16.30.200 grafana.lab.home.arpa
172.16.30.200 prometheus.lab.home.arpa
172.16.30.200 alertmanager.lab.home.arpa
```

The certificates are issued by the `step-ca-acme` ClusterIssuer
(`grafana-tls`, `prometheus-tls`, `alertmanager-tls`).

## Freelens metrics

The Freelens message *"Metrics are not available due to missing or invalid
Prometheus configuration"* means Freelens has no working Prometheus provider
configured. Configure it per cluster under **Settings → Metrics → Prometheus**:

- Service: `monitoring/kube-prometheus-stack-prometheus`
- Port: `9090`
- Path: `/`

In older Freelens versions the same value is entered as a single field:

```text
monitoring/kube-prometheus-stack-prometheus:9090/
```

or use **Auto-detect** / **Prometheus Operator** if the Freelens version still
offers it.

Known issue: **Freelens 1.8.0** broke auto-detection for kube-prometheus-stack
(and removed the custom Prometheus Operator URL). It reports exactly this
message. Use a newer Freelens release once the fix from
[freelensapp/freelens#1529](https://github.com/freelensapp/freelens/pull/1529)
is included, or downgrade to 1.7.0. The Prometheus stack itself is healthy;
verify with:

```bash
kubectl -n monitoring get pods
```

Freelens still uses metrics-server for some pod-list columns. This stack does
not install metrics-server, so `kubectl top` will remain unavailable until it is
installed separately. Grafana, Prometheus and the cluster/node views work from
this stack alone.

## Storage

Prometheus, Grafana and Alertmanager PVCs use `WORKLOAD_STORAGE_CLASS`
(default `cephfs`; Proxmox CSI `local-zfs` or `local-path` can be selected):

- Prometheus: 10 Gi, 3 days / 5 GiB retention
- Grafana: 2 Gi
- Alertmanager: 1 Gi

`local-path-provisioner` (fallback only) stores data on the node's EPHEMERAL
partition under `/var/local-path-provisioner` and is not node-independent.

Prometheus uses `storageSpec.disableMountSubPath: true` because Talos's
hostPath `subPath` handling currently mounts the wrong directory (the container
overlay instead of the PVC). Without it Prometheus fails with:

```text
open /prometheus/queries.active: permission denied
```

Storage is node-local and pinned to the node that first mounts the volume.
Prometheus cannot move to another node while keeping its data; this is
acceptable for the test lab. GitLab should use shared storage
(NFS/Proxmox-backed) later.

## Scrape targets

Enabled: API server, kubelet/cAdvisor, CoreDNS, node-exporter,
kube-state-metrics, Alertmanager, Grafana and the Prometheus Operator.

Disabled because Talos keeps these on localhost:
`kubeControllerManager`, `kubeScheduler`, `kubeProxy` and `kubeEtcd`.

Etcd metrics can be enabled later with a Talos machine-config patch:

```yaml
cluster:
  etcd:
    extraArgs:
      listen-metrics-urls: http://0.0.0.0:2381
```

then set `kubeEtcd.enabled: true` and point `kubeEtcd.endpoints` at the control
plane node IPs.

## Dashboards

Prometheus discovers ServiceMonitors, PodMonitors, ScrapeConfigs and
PrometheusRules in all namespaces. Grafana's dashboard sidecar searches all
namespaces for ConfigMaps labelled `grafana_dashboard: "1"`.

GitLab's ServiceMonitors and PodMonitors are enabled by `make gitlab`, so no
change to this monitoring release is needed for GitLab metrics.

See [`grafana.md`](grafana.md) for:

- importing dashboards from grafana.com and provisioning them as ConfigMaps,
- GitLab and GitLab Runner dashboard recommendations,
- the Proxmox VE exporter and dashboard installed by `make proxmox-monitoring`.

## Uninstall

```bash
./scripts/install-monitoring.sh --uninstall
```

This removes the Helm release, the `monitoring` namespace, its PVCs and the
Prometheus Operator CRDs. If the fallback `local-path-provisioner` was
installed, remove it with:

```bash
helm uninstall local-path-provisioner -n local-path-storage
```
