#!/usr/bin/env bash
# Download a Grafana dashboard JSON from grafana.com.
set -Eeuo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: download-grafana-dashboard.sh <dashboard-id> <output-file> [options]

Options:
  --revision <n>          Download a specific revision (default: latest)
  --datasource-uid <uid>  Replace ${DS_PROMETHEUS} with this datasource UID
  -h, --help              Show this help
EOF
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

dashboard_id="${1:-}"
output="${2:-}"
if [[ -z "$dashboard_id" || -z "$output" ]]; then
  usage
  exit 1
fi
shift 2

revision="latest"
datasource_uid=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --revision)
      [[ $# -ge 2 ]] || die "--revision requires a value"
      revision="$2"
      shift 2
      ;;
    --revision=*)
      revision="${1#*=}"
      shift
      ;;
    --datasource-uid)
      [[ $# -ge 2 ]] || die "--datasource-uid requires a value"
      datasource_uid="$2"
      shift 2
      ;;
    --datasource-uid=*)
      datasource_uid="${1#*=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[[ "$dashboard_id" =~ ^[0-9]+$ ]] || die "dashboard id must be numeric: $dashboard_id"
[[ "$revision" == latest || "$revision" =~ ^[0-9]+$ ]] ||
  die "revision must be 'latest' or a number: $revision"
if [[ -n "$datasource_uid" ]]; then
  [[ "$datasource_uid" =~ ^[A-Za-z0-9._-]+$ ]] ||
    die "invalid datasource UID: $datasource_uid"
fi

for cmd in curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

output_dir="$(dirname "$output")"
mkdir -p "$output_dir"
tmp_file="$(mktemp "${output}.tmp.XXXXXX")"
trap 'rm -f "$tmp_file"' EXIT

url="https://grafana.com/api/dashboards/${dashboard_id}/revisions/${revision}/download"
printf '==> downloading dashboard %s (%s)\n' "$dashboard_id" "$revision" >&2
curl -fsSL "$url" -o "$tmp_file"

jq -e . "$tmp_file" >/dev/null 2>&1 || die "downloaded file is not valid JSON"

if [[ -n "$datasource_uid" ]]; then
  sed -i "s|\${DS_PROMETHEUS}|${datasource_uid}|g" "$tmp_file"
fi

mv "$tmp_file" "$output"
trap - EXIT
printf '==> wrote %s\n' "$output" >&2
