# Grafana alerts to ntfy

The lab runs an ntfy server in `proxmox-docker-testing`
(`https://ntfy.lab.home.arpa`, `172.16.173.17`; see its `doc/ntfy.md`). PVE and
PBS already send their notifications there. This page sends Grafana (and
Alertmanager) alerts to the same server, so they show up together, for example
in the GNOME notification center.

## Automated setup

```bash
make monitoring-notifications
```

(`scripts/install-monitoring-notifications.sh`.) It:

- adds `172.16.173.17 ntfy.lab.home.arpa` to
  `../proxmox-docker-testing/dnsmasq/hosts.d/extra.hosts` (dnsmasq reloads it
  live) and checks that ntfy answers over TLS. Add the same line to
  `/etc/hosts` on the workstation;
- stores the step-ca root in the ConfigMap `monitoring/ntfy-ca`;
- configures Alertmanager (helm `--reuse-values`) with an `ntfy` receiver as the
  default route to topic `alertmanager`; `Watchdog` and `InfoInhibitor` go to a
  null receiver;
- provisions the Grafana contact point `ntfy` (topic `grafana`, lab CA included)
  and makes it the default notification policy.

Rerun it after `make monitoring`, which resets the Alertmanager config. Topics
can be changed with `NTFY_TOPIC_ALERTMANAGER` and `NTFY_TOPIC_GRAFANA`.
`./scripts/install-monitoring-notifications.sh --uninstall` reverts it.

The sections below describe the same setup by hand.

## What was checked

From a pod in the `monitoring` namespace:

- `ntfy.lab.home.arpa` resolves and port 443 is reachable.
- TLS verification **fails**: pods do not trust the lab CA. Use the CA
  certificate below, or the alternative in [TLS](#tls).
- ntfy accepts Grafana and Alertmanager payloads directly with its built-in
  templates (`?template=grafana` and `?template=alertmanager`), so no custom
  payload is needed.

## Grafana contact point

1. Grafana (`https://grafana.lab.home.arpa`) -> **Alerting** -> **Contact
   points** -> **Add contact point**.
2. Name: `ntfy`. Integration: **Webhook**.
3. URL:

   ```text
   https://ntfy.lab.home.arpa/grafana?template=grafana
   ```

   `grafana` is the topic; `template=grafana` makes ntfy render the title and
   message from Grafana's payload.
4. Method `POST`. Leave the rest default.
5. Under TLS settings (optional section), paste the lab CA, see [TLS](#tls).
6. **Test** sends a sample alert; save when it arrives.
7. **Alerting** -> **Notification policies**: set the default contact point to
   `ntfy`, or add a child policy for the alerts you want.

To subscribe (browser, app, GNOME desktop notifications, troubleshooting), see
`../proxmox-docker-testing/doc/ntfy.md`; the topics here are `grafana` and
`alertmanager`.

## Alertmanager (Prometheus alerts)

Prometheus rules (the kube-prometheus-stack defaults) fire through
Alertmanager, not through Grafana. Grafana can also display them, but to get a
notification for each one, add a receiver to Alertmanager, for example via the
Helm values (`alertmanager.config`):

```yaml
alertmanager:
  config:
    route:
      receiver: ntfy
    receivers:
      - name: ntfy
        webhook_configs:
          - url: https://ntfy.lab.home.arpa/alertmanager?template=alertmanager
            send_resolved: true
            http_config:
              tls_config:
                ca_file: /etc/alertmanager/certs/root_ca.crt
```

`ca_file` needs the CA mounted into the Alertmanager pod (a ConfigMap listed in
`alertmanagerSpec.configMaps` is mounted under `/etc/alertmanager/configmaps/<name>/`;
adjust the path accordingly). Not applied by this repo yet.

## TLS

Pods do not trust the lab CA, so the webhook must be given it. Get the root:

```bash
curl -sk https://172.16.173.16:9000/roots.pem          # step-ca, as in install-monitoring.sh
# or: ../proxmox-docker-testing/step-ca/certs/root_ca.crt
```

- **Grafana:** paste the PEM into the webhook's TLS settings (CA certificate)
  if your Grafana version offers it. Grafana here is 13.x; check that the
  webhook form has a TLS section. This was not verified in the UI.
- **Fallback:** the TLS option "skip verification" on the same form. It is
  acceptable on this isolated lab network, but weaker.

## Test

Alertmanager: fire a throwaway alert through its API.

```bash
curl -s --cacert cluster/rendered/step-ca-roots.pem -X POST https://alertmanager.lab.home.arpa/api/v2/alerts \
  -H 'Content-Type: application/json' \
  -d '[{"labels":{"alertname":"NtfyTest","severity":"info","namespace":"monitoring"},"annotations":{"summary":"test"}}]'
```

It arrives on `alertmanager` after the route's `group_wait` (30s). Grafana: use
**Test** on the `ntfy` contact point in the UI. To test only ntfy and the
template, without Grafana:

```bash
curl -s -X POST 'https://ntfy.lab.home.arpa/grafana?template=grafana' \
  -H 'Content-Type: application/json' \
  -d '{"title":"[FIRING:1] Test","message":"hello","status":"firing"}'
```
