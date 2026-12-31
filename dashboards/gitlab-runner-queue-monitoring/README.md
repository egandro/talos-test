# gitlab-runner-queue-monitoring

Makes **CI jobs that wait for a runner** visible in Grafana, grouped by tag
set, and flags jobs whose tags **no runner supports**.

## Why

This lab has no catch-all runners: every runner is registered with
`run_untagged=false` and its own tag (`default`, `fastlane`, `airgap`). A job
with a missing or unknown tag is never picked up. GitLab leaves it `pending`
("stuck") until the project job timeout, then fails it. Nothing in GitLab's
own metrics says *which tag* was asked for, so this adds that.

## What you get

- Dashboard **GitLab CI Runner Tags** in Grafana (folder: General). It says on top that it was created by Claude and that it is polled, not live, and shows the poll interval, the age of the data and roughly when the next update comes. "Runner tags" are a job's `tags:` (not git tags):
  - exporter status, pending jobs, unsupported-tag jobs, matching-runner-offline jobs, oldest pending job
  - pending jobs and oldest pending age over time, per tag set
  - table of pending jobs per tag set, with unsupported count
  - table of registered runners and their tags
  - list of pending jobs, one row each (oldest first); click the job (or its pipeline) or the project to open it in GitLab in a new tab
  - GitLab's own `ci_pending_builds` and jobs dropped as stuck/timeout
- Alerts (PrometheusRule `gitlab/gitlab-runner-tags`):
  - `GitLabJobTagsUnsupported`: unsupported tags pending for 5 min
  - `GitLabJobsNoOnlineRunner`: only offline runners match, for 10 min
  - `GitLabRunnerTagsExporterDown`: no data for 10 min

## Install / remove

```bash
make install     # here, or `make gitlab-runner-queue-monitoring` from talos-test/
make uninstall   # or `make gitlab-runner-queue-monitoring-remove`; also deletes the GitLab token
make status      # what is deployed
make logs        # exporter log (errors show up here)
make metrics     # print the raw metrics
```

`make install` is idempotent. It is part of the top-level `make all`, after
`gitlab-runner-monitoring`. Needs GitLab and kube-prometheus-stack running.
Image: `python:3.13-alpine` (override with `EXPORTER_IMAGE=...`).

## How it works

```text
GitLab GraphQL (jobs, runners) --every 30s--> exporter (Deployment, :9876/metrics)
                                                   ^ ServiceMonitor
                                      Prometheus --+--> Grafana dashboard + alerts
```

1. `scripts/token.sh` creates a `read_api` personal access token for `root`
   (instance-wide job listing is admin-only) and stores it in the Secret
   `gitlab-runner-tags-token`. It expires after 364 days; rerun
   `make uninstall install` to rotate it.
2. The exporter (`exporter/exporter.py`, standard library only, mounted from a
   ConfigMap) queries pending jobs and all runners.
3. A pending job is **unmatched** when its tags are not a subset of any
   unpaused runner's tags (untagged jobs need a runner with `run_untagged`).
   It is **no online runner** when it is matched, but only by offline runners.
4. Prometheus scrapes it through the ServiceMonitor; the dashboard is a
   ConfigMap labelled `grafana_dashboard=1`, picked up by the Grafana sidecar.

Why a Deployment and not a CronJob: Prometheus scrapes a live endpoint, and a
CronJob has none between runs.

## Metrics

| Metric | Labels | Meaning |
| --- | --- | --- |
| `gitlab_runner_tags_pending_jobs` | `tags` | pending jobs per sorted tag set (`(untagged)` = no tags) |
| `gitlab_runner_tags_pending_oldest_age_seconds` | `tags` | age of the oldest pending job |
| `gitlab_runner_tags_pending_unmatched_jobs` | `tags` | pending jobs no runner can take |
| `gitlab_runner_tags_pending_no_online_runner_jobs` | `tags` | pending jobs whose runners are all offline |
| `gitlab_runner_tags_pending_job_info` | `name`, `project`, `tags`, `supported`, `stuck`, `job_id`, `url` | one series per pending job, value = seconds waiting; feeds the clickable list |
| `gitlab_runner_tags_runner_tag` | `runner`, `tag`, `status`, `paused`, `type` | registered tags, value 1 |
| `gitlab_runner_tags_runner_run_untagged` | `runner` | 1 if the runner takes untagged jobs |
| `gitlab_runner_tags_jobs_truncated` | | 1 if more than `MAX_JOBS` (5000) were pending |
| `gitlab_runner_tags_exporter_up` | | 1 if the last poll worked |

## Limits

- Runner scope (instance/group/project) is ignored: a project runner counts as
  supporting its tags for every job.
- The job list shows at most 200 jobs (`MAX_JOB_LIST`, oldest first); series come and go as jobs start and finish.
- Job links use `https://gitlab.$(LAB_DOMAIN)`; override with `make install GITLAB_EXTERNAL_URL=https://...`.
- At most 100 tag sets are listed (rest folded into `tags="other"`) to cap
  label cardinality.
- Only jobs in `pending` are seen. Jobs already dropped by the timeout show up
  in `gitlab_ci_job_failure_reasons` (panel on the dashboard).
- A matching runner being online does not mean it has free capacity.

## Files

| Path | Purpose |
| --- | --- |
| `Makefile` | install, uninstall, status, logs, metrics |
| `exporter/exporter.py` | the exporter |
| `k8s/exporter.yaml` | Deployment, Service, ServiceMonitor (namespace `gitlab`) |
| `k8s/alerts.yaml` | PrometheusRule |
| `dashboards/gitlab-runner-queue-monitoring.json` | Grafana dashboard |
| `scripts/token.sh` | create/remove the API token Secret |
