#!/usr/bin/env bash
# Shared helpers for the provider scripts under scripts/iso and scripts/capmox.
# Sourced by the top-level wrappers and by each provider script.

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "$_LIB_DIR/.." && pwd)}"
export ROOT_DIR

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

is_true() {
  case "${1,,}" in
    1|true|yes|y|on) return 0 ;;
    *) return 1 ;;
  esac
}

# Save an explicit TALOS_PROVIDER=... on the command line so sourcing env.sample/.env
# cannot override it.
_TALOS_PROVIDER_OVERRIDE="${TALOS_PROVIDER:-}"

for _env_file in "$ROOT_DIR/env.sample" "$ROOT_DIR/.env" "$ROOT_DIR/config/network.env"; do
  if [[ -f "$_env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$_env_file"
    set +a
  fi
done
unset _env_file

if [[ -n "${_TALOS_PROVIDER_OVERRIDE:-}" ]]; then
  TALOS_PROVIDER="$_TALOS_PROVIDER_OVERRIDE"
fi
unset _TALOS_PROVIDER_OVERRIDE

TALOS_PROVIDER="${TALOS_PROVIDER:-iso}"
TALOS_PROVIDER="${TALOS_PROVIDER,,}"
case "$TALOS_PROVIDER" in
  iso|capmox) ;;
  *) die "unknown TALOS_PROVIDER '$TALOS_PROVIDER' (expected iso or capmox)" ;;
esac
export TALOS_PROVIDER

PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"
PVE_ROOT_USER="${PVE_ROOT_USER:-root}"
PVE_SSH_PORT="${PVE_SSH_PORT:-22}"
export PVE_HOST PVE_ROOT_USER PVE_SSH_PORT

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

dispatch() {
  local action="$1" script
  shift
  script="$ROOT_DIR/scripts/$TALOS_PROVIDER/$action.sh"
  [[ -x "$script" ]] ||
    die "action '$action' is not available for TALOS_PROVIDER=$TALOS_PROVIDER (missing $script)"
  exec "$script" "$@"
}

# Resolve a Talos version against the Image Factory. Echoes the canonical vX.Y.Z.
talos_factory_version() {
  local requested="$1" factory_url="$2" versions_json version
  command -v curl >/dev/null 2>&1 || die "required command not found: curl"
  command -v jq >/dev/null 2>&1 || die "required command not found: jq"
  versions_json="$(curl -fsSL --retry 3 "$factory_url/versions")" ||
    die "could not fetch $factory_url/versions"
  if [[ "$requested" == "latest" ]]; then
    version="$(
      jq -r '.[]' <<<"$versions_json" |
        grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' |
        sort -V |
        tail -n1
    )"
    [[ -n "$version" ]] || die "could not determine the latest stable version"
  else
    version="$requested"
    [[ "$version" == v* ]] || version="v$version"
  fi
  if ! jq -e --arg v "$version" 'index($v) != null' <<<"$versions_json" >/dev/null; then
    die "Talos version '$version' is not available in the Image Factory"
  fi
  printf '%s\n' "$version"
}

# Create an Image Factory schematic. Echoes the schematic id.
talos_factory_schematic_id() {
  local factory_url="$1" qemu_guest_agent="$2" request response id
  command -v curl >/dev/null 2>&1 || die "required command not found: curl"
  command -v jq >/dev/null 2>&1 || die "required command not found: jq"
  if is_true "$qemu_guest_agent"; then
    request='{"customization":{"systemExtensions":{"officialExtensions":["siderolabs/qemu-guest-agent"]}}}'
  else
    request='{"customization":{}}'
  fi
  response="$(
    curl -fsS --retry 3 -X POST "$factory_url/schematics" \
      -H 'Content-Type: application/json' \
      --data "$request"
  )" || die "could not create schematic"
  id="$(jq -r '.id // empty' <<<"$response")"
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || die "unexpected schematic response: $response"
  printf '%s\n' "$id"
}
