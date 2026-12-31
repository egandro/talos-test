#!/usr/bin/env python3
"""Prometheus exporter: GitLab CI jobs waiting for a runner, grouped by tag set.

Reads two things from the GitLab GraphQL API (admin token, scope read_api):
  * pending jobs   -> jobs(statuses: [PENDING])
  * runners + tags -> runners

A pending job is "unmatched" when no registered, unpaused runner could ever
take it: the job's tags must be a subset of the runner's tags, and a job with
no tags needs a runner with run_untagged=true.
Standard library only.
"""
import json
import os
import sys
import threading
import time
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GITLAB_URL = os.environ.get("GITLAB_URL", "http://gitlab-webservice-default.gitlab.svc:8181").rstrip("/")
TOKEN = os.environ["GITLAB_TOKEN"]
INTERVAL = int(os.environ.get("POLL_INTERVAL", "30"))
PORT = int(os.environ.get("PORT", "9876"))
MAX_TAG_SETS = int(os.environ.get("MAX_TAG_SETS", "100"))
MAX_JOBS = int(os.environ.get("MAX_JOBS", "5000"))
MAX_JOB_LIST = int(os.environ.get("MAX_JOB_LIST", "200"))
EXTERNAL_URL = os.environ.get("GITLAB_EXTERNAL_URL", "").rstrip("/")
UNTAGGED = "(untagged)"

JOBS_Q = """query($after: String) { jobs(statuses: [PENDING], first: 100, after: $after) {
  pageInfo { hasNextPage endCursor } nodes { id name webPath refName pipeline { path } stuck tags queuedAt createdAt } } }"""
RUNNERS_Q = """query($after: String) { runners(first: 100, after: $after) {
  pageInfo { hasNextPage endCursor }
  nodes { description status runUntagged paused runnerType tagList } } }"""

state = {"text": "# no data yet\n"}
lock = threading.Lock()


def gql(query, variables):
    req = urllib.request.Request(
        GITLAB_URL + "/api/graphql",
        data=json.dumps({"query": query, "variables": variables}).encode(),
        headers={"PRIVATE-TOKEN": TOKEN, "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        body = json.load(r)
    if body.get("errors"):
        raise RuntimeError(json.dumps(body["errors"])[:300])
    return body["data"]


def paged(query, field, limit):
    out, after = [], None
    while len(out) < limit:
        conn = gql(query, {"after": after})[field]
        if conn is None:  # jobs() returns null for non-admins
            raise RuntimeError(f"{field} returned null: token user is not an admin")
        out += conn["nodes"]
        if not conn["pageInfo"]["hasNextPage"]:
            break
        after = conn["pageInfo"]["endCursor"]
    return out


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")


def line(name, labels, value):
    lab = ",".join(f'{k}="{esc(v)}"' for k, v in labels.items())
    return f"{name}{{{lab}}} {value}" if lab else f"{name} {value}"


def collect():
    now = time.time()
    jobs = paged(JOBS_Q, "jobs", MAX_JOBS)
    runners = paged(RUNNERS_Q, "runners", 1000)

    usable = [r for r in runners if not r["paused"]]

    def covered(tags, pool):
        t = set(tags)
        return any((t <= set(r["tagList"])) if t else r["runUntagged"] for r in pool)

    online = [r for r in usable if r["status"] == "ONLINE"]
    sets = {}
    for j in jobs:
        tags = sorted(set(j["tags"] or []))
        s = sets.setdefault(tuple(tags), {"n": 0, "oldest": 0.0})
        s["n"] += 1
        ts = j.get("queuedAt") or j.get("createdAt")
        if ts:
            age = now - datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
            s["oldest"] = max(s["oldest"], age)

    # cardinality guard: keep the biggest tag sets, fold the rest into "other"
    ranked = sorted(sets.items(), key=lambda kv: -kv[1]["n"])
    keep, rest = ranked[:MAX_TAG_SETS], ranked[MAX_TAG_SETS:]

    out = []
    add = out.append
    add("# HELP gitlab_runner_tags_pending_jobs Pending CI jobs per tag set.")
    add("# TYPE gitlab_runner_tags_pending_jobs gauge")
    ages = ["# HELP gitlab_runner_tags_pending_oldest_age_seconds Age of the oldest pending job per tag set.",
            "# TYPE gitlab_runner_tags_pending_oldest_age_seconds gauge"]
    unm = ["# HELP gitlab_runner_tags_pending_unmatched_jobs Pending jobs no registered unpaused runner can ever take (tags unsupported).",
           "# TYPE gitlab_runner_tags_pending_unmatched_jobs gauge"]
    off = ["# HELP gitlab_runner_tags_pending_no_online_runner_jobs Pending jobs whose tags are supported only by runners that are not online.",
           "# TYPE gitlab_runner_tags_pending_no_online_runner_jobs gauge"]
    for tags, s in keep:
        lab = {"tags": ",".join(tags) or UNTAGGED}
        matched = covered(tags, usable)
        add(line("gitlab_runner_tags_pending_jobs", lab, s["n"]))
        ages.append(line("gitlab_runner_tags_pending_oldest_age_seconds", lab, round(s["oldest"])))
        unm.append(line("gitlab_runner_tags_pending_unmatched_jobs", lab, 0 if matched else s["n"]))
        off.append(line("gitlab_runner_tags_pending_no_online_runner_jobs", lab,
                        s["n"] if matched and not covered(tags, online) else 0))
    if rest:
        n = sum(s["n"] for _, s in rest)
        lab = {"tags": "other"}
        add(line("gitlab_runner_tags_pending_jobs", lab, n))
        ages.append(line("gitlab_runner_tags_pending_oldest_age_seconds", lab,
                         round(max(s["oldest"] for _, s in rest))))
        unm.append(line("gitlab_runner_tags_pending_unmatched_jobs", lab, 0))
        off.append(line("gitlab_runner_tags_pending_no_online_runner_jobs", lab, 0))
    out += ages + unm + off

    # one series per pending job (oldest first, capped) for the clickable list
    add("# HELP gitlab_runner_tags_pending_job_info One series per pending job; value = age in seconds. url opens the job in GitLab.")
    add("# TYPE gitlab_runner_tags_pending_job_info gauge")
    listed = []
    for j in jobs:
        ts = j.get("queuedAt") or j.get("createdAt")
        age = now - datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp() if ts else 0
        listed.append((age, j))
    for age, j in sorted(listed, key=lambda x: -x[0])[:MAX_JOB_LIST]:
        tags = sorted(set(j["tags"] or []))
        add(line("gitlab_runner_tags_pending_job_info", {
            "job_id": j["id"].rsplit("/", 1)[-1], "name": j["name"] or "?",
            "project": (j["webPath"] or "").split("/-/")[0].strip("/"),
            "project_url": EXTERNAL_URL + "/" + (j["webPath"] or "").split("/-/")[0].strip("/"),
            "ref": j.get("refName") or "",
            "pipeline_url": EXTERNAL_URL + ((j.get("pipeline") or {}).get("path") or ""),
            "pipeline_id": "Pipeline #" + ((j.get("pipeline") or {}).get("path") or "").rsplit("/", 1)[-1] + " \u2197",
            "tags": ",".join(tags) or UNTAGGED,
            "supported": "yes" if covered(tags, usable) else "NO",
            "stuck": str(bool(j.get("stuck"))).lower(),
            "url": EXTERNAL_URL + (j["webPath"] or ""),
        }, round(age)))

    add("# HELP gitlab_runner_tags_runner_tag Registered runner tags (value 1 per runner/tag).")
    add("# TYPE gitlab_runner_tags_runner_tag gauge")
    rununtagged = ["# HELP gitlab_runner_tags_runner_run_untagged 1 when the runner accepts untagged jobs.",
                   "# TYPE gitlab_runner_tags_runner_run_untagged gauge"]
    for r in runners:
        base = {"runner": r["description"] or "(no description)", "status": r["status"],
                "paused": str(r["paused"]).lower(), "type": r["runnerType"]}
        for t in (r["tagList"] or ["(no tags)"]):
            add(line("gitlab_runner_tags_runner_tag", {**base, "tag": t}, 1))
        rununtagged.append(line("gitlab_runner_tags_runner_run_untagged", {"runner": base["runner"]}, int(r["runUntagged"])))
    out += rununtagged
    add("# HELP gitlab_runner_tags_jobs_truncated 1 when MAX_JOBS cut the job list short.")
    add("# TYPE gitlab_runner_tags_jobs_truncated gauge")
    add(f"gitlab_runner_tags_jobs_truncated {int(len(jobs) >= MAX_JOBS)}")
    return out


def poll():
    while True:
        t0 = time.time()
        try:
            lines = collect()
            ok = 1
            last = time.time()
        except Exception as e:  # keep serving; report up=0
            print(f"poll failed: {e}", file=sys.stderr, flush=True)
            lines, ok, last = [], 0, None
        lines += ["# HELP gitlab_runner_tags_exporter_poll_interval_seconds How often the exporter polls the GitLab API.",
                  "# TYPE gitlab_runner_tags_exporter_poll_interval_seconds gauge",
                  f"gitlab_runner_tags_exporter_poll_interval_seconds {INTERVAL}",
                  "# TYPE gitlab_runner_tags_exporter_up gauge", f"gitlab_runner_tags_exporter_up {ok}",
                  "# TYPE gitlab_runner_tags_exporter_poll_duration_seconds gauge",
                  f"gitlab_runner_tags_exporter_poll_duration_seconds {time.time() - t0:.3f}"]
        if last:
            lines += ["# TYPE gitlab_runner_tags_exporter_last_success_timestamp_seconds gauge",
                      f"gitlab_runner_tags_exporter_last_success_timestamp_seconds {last:.0f}"]
        with lock:
            state["text"] = "\n".join(lines) + "\n"
        time.sleep(max(1, INTERVAL - (time.time() - t0)))


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ("/metrics", "/healthz"):
            self.send_error(404)
            return
        with lock:
            body = state["text"] if self.path == "/metrics" else "ok\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.end_headers()
        self.wfile.write(body.encode())

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    threading.Thread(target=poll, daemon=True).start()
    ThreadingHTTPServer(("", PORT), H).serve_forever()
