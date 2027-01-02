# Artifact Keeper user guide: using `ak` to audit Artifact Keeper

How to start the `ak` terminal UI, and how to use the `ak` command line to find out who did what in the lab
Artifact Keeper (AK). Installing `ak` and the lab login are in [artifact-keeper.md](artifact-keeper.md); this
guide starts after that. Commands below were run against the lab (server 1.13.0, `ak` 1.12.0). Where a command
needs a newer server than yours, `ak` says so.

## 1. Log in and start the TUI

```bash
make ak-login                                                               # once; adds the lab instance, logs in as admin
# Not needed if the lab CA is installed system-wide (the lab-ca-certificates deb). Only on a machine without it:
# export AK_CA_CERT=~/.config/artifact-keeper/artifacts.lab.home.arpa-ca.pem  # step-ca root; ak cannot store it, set it per shell
ak auth whoami                                                              # shows "is_admin": true for the admin login
ak tui                                                                      # the interactive dashboard
```

`ak tui` takes no options of its own beyond the global ones (`--instance`, `--ca-cert`, `--format`...). It reads
the same login as the other commands, so if `ak repo list` works, the TUI works. If it shows no data, check
the lab CA trust (system-wide, or `AK_CA_CERT`) and `ak doctor`.

### What the TUI shows

Panels, left to right: **Instances**, **Repositories** (name, format, size), **Artifacts** of the selected
repository. Further panels: **Security** (`4`), **Replication** (`5`), **Analytics** (`6`).

| Key | Does |
|---|---|
| `h` / `l` (or arrows) | move to the left / right panel |
| `j` / `k` (or arrows) | move down / up in a list |
| `Enter` | select, expand, drill into findings |
| `Esc` | back (findings to scans) |
| `Tab` | cycle the panels (1-6) |
| `4`, `5`, `6` | jump to Security, Replication, Analytics |
| `s` | global search across all repositories |
| `/` | filter the artifacts of the current repository |
| `i` | toggle the detail view |
| `r` | refresh |
| `?` | help |
| `q` or `Ctrl+C` | quit |

The TUI is for looking around. It has no audit-log panel: for "who did what" use the commands below.

## 2. Audit trail: who did what

AK records security-relevant actions in its audit log. Reading it needs an admin login.

```bash
ak admin audit list                                  # newest first, 20 per page
ak admin audit list --per-page 100 --page 2
ak admin audit list --action REPOSITORY_DELETED      # one kind of event
ak admin audit list --from 2026-12-10T00:00:00Z --to 2026-12-10T23:59:59Z
ak admin audit list --resource-type repository --resource-id <id>
ak admin audit list --correlation-id <id>            # everything one request did
ak admin audit list --user <user-id>                 # by user ID, not name
```

Piped output is JSON, a terminal gets a table (`--format table|json|yaml`). Each entry has `actor_username`,
`action`, `resource_type`, `resource_id`, `details`, `ip_address`, `correlation_id`, `created_at`.

Actions seen in the lab: `LOGIN`, `LOGOUT`, `USER_CREATED`, `USER_DELETED`, `REPOSITORY_CREATED`,
`REPOSITORY_DELETED`, `PERMISSION_RULE_CREATED`, `API_TOKEN_CREATED`, `API_TOKEN_REVOKED`, `ARTIFACT_DOWNLOADED`.
The server names them, so use these exact spellings with `--action`.

```bash
# What happened, in numbers (last 100 entries):
ak admin audit list --per-page 100 | jq -r '.items[]|"\(.action)\t\(.resource_type)"' | sort | uniq -c | sort -rn

# Which repositories were created or deleted, by whom, when:
ak admin audit list --action REPOSITORY_CREATED --per-page 50 | jq -c '.items[]|{t:.created_at,who:.actor_username,repo:.details.key}'
ak admin audit list --action REPOSITORY_DELETED --per-page 50 | jq -c '.items[]|{t:.created_at,who:.actor_username,repo:.details.key}'
```

**Client IPs are not useful in the lab.** Every request, from CI pods, from nodes and from your workstation, shows
as the office-ingress controller's pod IP (`10.244.1.81` at the time of writing). Filter by user, not by IP.

## 3. Downloads: who pulled what

The audit log only has some download events. The download list is the complete source, and it also covers
pull-through cache serves.

```bash
ak admin downloads list --per-page 20
ak admin downloads list --repo nugetorg --source proxy          # only cache serves
ak admin downloads list --source hosted --downloader anonymous  # logged-out pulls from hosted repos
ak admin downloads list --artifact containers/<path>
ak admin downloads by-user <user-id>
ak admin downloads by-ip <ip>
```

`--source hosted` is a file in a repository AK stores itself (for example our images), `proxy` is a package that
a remote repository fetched from upstream (`npmjs`, `nugetorg`, `dockerhub`). The server records downloads in the
background, so one can take a moment to show up. The CLIENT column tells containerd, go-containerregistry, NuGet
and so on apart.

Blast radius, "who received this artifact or CVE":

```bash
ak admin blast-radius artifact <repo>/<path>                    # only counts downloads of artifacts with scan findings
ak admin blast-radius artifact <repo>/<path> --accessible-users # who could have downloaded it but has not
ak admin blast-radius cve CVE-2026-XXXXX
```

## 4. Access review: who can do what

```bash
ak admin users list                          # users: admin yes/no, active, local or SSO
ak admin users roles <user-id>
ak admin users tokens list <user-id>         # API tokens of one user
ak permission list                           # fine-grained rules: principal, target repository, actions
ak service-account list                      # service accounts and how many tokens each has
ak repo-token list <repo>                    # tokens scoped to one repository
ak group --help                              # groups
```

In the lab you should see: `admin`, the system account `_ak_scanner`, the pull user `talos-registry`, and
one `read` permission rule per cache or registry repository for `talos-registry`. Anything else is worth a look
in the audit log (`USER_CREATED`, `PERMISSION_RULE_CREATED`, `API_TOKEN_CREATED`).

## 5. Integrity, vulnerabilities and holds

```bash
ak admin storage-scrub run --max-objects 1000   # re-read stored files and compare with their recorded SHA-256
ak admin storage-scrub findings                 # what earlier runs found; [] means nothing
ak admin security findings                      # open vulnerabilities, one row per artifact and advisory
ak admin security scan-queue                    # pending, running and failed scan jobs
ak admin holds summary                          # quarantine and age-gate counts
ak admin holds quarantine                       # what is held back from download
ak admin holds policy-blocks                    # what the scan policy refuses now
ak admin trash --help                           # soft-deleted artifacts: list, restore, purge
```

Careful: `storage-scrub run` **can repair objects** and the server may cut a long run short. Bound it with
`--max-objects` or `--max-bytes`. `security findings` needs a 1.12+ server.

## 6. Configuration drift

Export the repositories and their settings as one document and compare it later. `plan` changes nothing:

```bash
ak admin config export > ak-config.json            # credentials are never included, only secret_ref placeholders
ak admin config plan ak-config.json                # create / update / unchanged / not_in_document
```

Example result when nothing changed:
`{"create":[],"update":[],"unchanged":["containers","cpp-libraries","dockerhub","npmjs","nugetorg"],"not_in_document":[],...,"applicable":true,"applied":false}`.
Keep the exported file in git or a backup, and run `plan` now and then. A repository that someone added shows
up under `not_in_document`, a changed setting under `update`.

Do **not** run `ak admin config apply` (or `plan --prune`) casually: `apply` creates and updates repositories to
match the document.

## 7. Live view and health

```bash
ak events tail                 # stream of change events until Ctrl+C; JSON, one document per event
ak doctor                      # instance reachable, login, package manager configs, version mismatch
ak monitoring --help           # server health, readiness, metrics, alerts
ak admin stats                 # system statistics
```

`ak doctor` currently warns that the server (1.13.0) is newer than `ak` (1.12.0). Upgrade `ak` (see
[artifact-keeper.md](artifact-keeper.md)) if a command reports an API mismatch.

## 8. A quick weekly audit

```bash
# export AK_CA_CERT=~/.config/artifact-keeper/artifacts.lab.home.arpa-ca.pem   # only without the system-wide lab CA
ak admin audit list --from "$(date -u -d '7 days ago' +%FT%TZ)" --per-page 100 --format table   # what happened
ak admin users list --format table && ak permission list --format table                         # who has access
ak admin downloads list --downloader anonymous --per-page 50 --format table                      # logged-out pulls
ak admin storage-scrub findings && ak admin security findings                                    # integrity, CVEs
ak admin config plan ak-config.json                                                              # drift
```

## Notes

- Audit and user commands are **admin-only**. The lab login (`make ak-login`) is the admin. A browser or device
  login (`ak auth login`, the default at a terminal) has no admin scope: use `--password` or an API token.
- `ak ... --help` always shows the real options for your version. Add `--format json` when scripting.
- `make ak-logout` removes the lab instance from `ak` again.
