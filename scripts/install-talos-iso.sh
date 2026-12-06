#!/usr/bin/env bash
# Download a Talos Linux bare-metal amd64 ISO from the Talos Image Factory
# using Proxmox' own download-url API on the PVE node.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

# Load defaults from env.sample, then user overrides from .env.
for env_file in "$root_dir/env.sample" "$root_dir/.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

FACTORY_URL="${TALOS_FACTORY_URL:-https://factory.talos.dev}"
TALOS_VERSION="${TALOS_VERSION:-v1.14.7}"
QEMU_GUEST_AGENT="${TALOS_QEMU_GUEST_AGENT:-true}"
PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"
PVE_ROOT_USER="${PVE_ROOT_USER:-root}"
PVE_SSH_PORT="${PVE_SSH_PORT:-22}"
PVE_NODE="${PVE_NODE:-${PVE_HOST%%.*}}"
PVE_STORAGE="${TALOS_PVE_STORAGE:-shared}"

url_only=false
force=false

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Download a Talos bare-metal amd64 ISO from the Talos Image Factory to the
'${PVE_STORAGE}' storage on ${PVE_HOST}.

Options:
  --version <vX.Y.Z|latest>   Talos version (default: ${TALOS_VERSION})
  --with-qemu-guest-agent     Include siderolabs/qemu-guest-agent
  --no-qemu-guest-agent       Do not include qemu-guest-agent
  --url-only                  Print version, schematic ID and URL, then exit
  --force                     Replace an existing ISO
  -h, --help                  Show this help
EOF
}

is_true() {
  case "${1,,}" in
    1|true|yes|y|on) return 0 ;;
    *) return 1 ;;
  esac
}

while (($#)); do
  case "$1" in
    --version)
      (($# >= 2)) || die "--version requires a value"
      TALOS_VERSION="$2"
      shift 2
      ;;
    --with-qemu-guest-agent)
      QEMU_GUEST_AGENT=true
      shift
      ;;
    --no-qemu-guest-agent)
      QEMU_GUEST_AGENT=false
      shift
      ;;
    --url-only)
      url_only=true
      shift
      ;;
    --force)
      force=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (try --help)"
      ;;
  esac
done

for cmd in curl jq ssh; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

# --- Resolve the Talos version ------------------------------------------------

log "querying Talos Image Factory versions"
versions_json="$(curl -fsSL --retry 3 "$FACTORY_URL/versions")" ||
  die "could not fetch $FACTORY_URL/versions"

if [[ "$TALOS_VERSION" == "latest" ]]; then
  TALOS_VERSION="$(
    jq -r '.[]' <<<"$versions_json" |
      grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' |
      sort -V |
      tail -n1
  )"
  [[ -n "$TALOS_VERSION" ]] || die "could not determine the latest stable version"
else
  [[ "$TALOS_VERSION" == v* ]] || TALOS_VERSION="v$TALOS_VERSION"
fi

if ! jq -e --arg v "$TALOS_VERSION" 'index($v) != null' <<<"$versions_json" >/dev/null; then
  die "Talos version '$TALOS_VERSION' is not available in the Image Factory"
fi
log "using Talos $TALOS_VERSION"

# --- Create the schematic -----------------------------------------------------

if is_true "$QEMU_GUEST_AGENT"; then
  schematic_request='{"customization":{"systemExtensions":{"officialExtensions":["siderolabs/qemu-guest-agent"]}}}'
  extension_suffix="-qemu-guest-agent"
else
  schematic_request='{"customization":{}}'
  extension_suffix=""
fi

log "creating Image Factory schematic"
schematic_response="$(
  curl -fsS --retry 3 -X POST "$FACTORY_URL/schematics" \
    -H 'Content-Type: application/json' \
    --data "$schematic_request"
)" || die "could not create schematic"

schematic_id="$(jq -r '.id // empty' <<<"$schematic_response")"
[[ "$schematic_id" =~ ^[0-9a-f]{64}$ ]] ||
  die "unexpected schematic response: $schematic_response"

iso_url="$FACTORY_URL/image/$schematic_id/$TALOS_VERSION/metal-amd64.iso"
iso_name="talos-${TALOS_VERSION}-metal-amd64${extension_suffix}.iso"

if $url_only; then
  printf 'TALOS_VERSION=%s\n' "$TALOS_VERSION"
  printf 'TALOS_SCHEMATIC=%s\n' "$schematic_id"
  printf 'TALOS_ISO_NAME=%s\n' "$iso_name"
  printf 'TALOS_ISO_URL=%s\n' "$iso_url"
  exit 0
fi

# --- Download through the PVE API over SSH ------------------------------------

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

volume_id="$PVE_STORAGE:iso/$iso_name"

if ! $force && pve_ssh pvesm list "$PVE_STORAGE" --content iso | grep -Fq "$volume_id"; then
  log "$volume_id already exists (use --force to replace it)"
  exit 0
fi

if $force; then
  pve_ssh pvesm free "$volume_id" >/dev/null 2>&1 || true
fi

log "downloading $iso_name with pvesh"
create_output="$(
  pve_ssh pvesh create "/nodes/$PVE_NODE/storage/$PVE_STORAGE/download-url" \
    --content iso --filename "$iso_name" --url "$iso_url"
)" || die "PVE could not download $iso_url"

# pvesh may stream the downloader log before printing the final UPID line.
upid="$(grep -oE 'UPID:[^[:space:]]+' <<<"$create_output" | tail -n1 || true)"
[[ -n "$upid" ]] || die "unexpected PVE response: ${create_output:0:300}"

printf '==> waiting for task'
deadline=$((SECONDS + 3600))
while true; do
  if ((SECONDS > deadline)); then
    printf '\n'
    die "download did not finish within 3600s"
  fi

  status_json="$(pve_ssh pvesh get "/nodes/$PVE_NODE/tasks/$upid/status" --output-format json 2>/dev/null || true)"
  status="$(jq -r '.status // empty' <<<"$status_json" 2>/dev/null || true)"

  if [[ "$status" == "stopped" ]]; then
    exitstatus="$(jq -r '.exitstatus // empty' <<<"$status_json")"
    if [[ "$exitstatus" == "OK" ]]; then
      printf ' done\n'
      break
    fi
    printf '\n'
    pve_ssh pvesh get "/nodes/$PVE_NODE/tasks/$upid/log" >&2 || true
    die "PVE download failed: ${exitstatus:-unknown error}"
  fi

  printf '.'
  sleep 3
done

volume_row="$(pve_ssh pvesm list "$PVE_STORAGE" --content iso | awk -v v="$volume_id" '$1 == v')"
[[ -n "$volume_row" ]] || die "PVE does not list $volume_id"
size="$(awk '{print $4}' <<<"$volume_row")"
((size > 100000000)) || die "downloaded ISO looks too small ($size bytes)"
iso_path="$(pve_ssh pvesm path "$volume_id")"

cat <<EOF

Talos ISO ready
  Version: $TALOS_VERSION
  Volume:  $volume_id
  Path:    $PVE_HOST:$iso_path
  Size:    $size bytes
EOF
