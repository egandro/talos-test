#!/usr/bin/env bash
# Shared helpers for the CAPMOX scripts.
# Sourced by the top-level wrappers and by each CAPMOX script.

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

for _env_file in "$ROOT_DIR/env.sample" "$ROOT_DIR/.env" "$ROOT_DIR/config/network.env"; do
  if [[ -f "$_env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$_env_file"
    set +a
  fi
done
unset _env_file

PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"
PVE_ROOT_USER="${PVE_ROOT_USER:-root}"
PVE_SSH_PORT="${PVE_SSH_PORT:-22}"
export PVE_HOST PVE_ROOT_USER PVE_SSH_PORT

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

pve_node_ssh() {
  local node="$1" host
  shift
  case "$node" in
    *.*) host="$node" ;;
    *) host="${node}.${LAB_DOMAIN:-lab.home.arpa}" ;;
  esac
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "${PVE_SSH_PORT:-22}" "${PVE_ROOT_USER:-root}@${host}" "$@"
}

talos_template_vmids() {
  printf '%s\n' "${TALOS_TEMPLATE_VMIDS:-pve1=9001 pve2=9002 pve3=9003}"
}

talos_template_vmid_for_node() {
  local node="$1" pair
  for pair in $(talos_template_vmids); do
    if [[ "${pair%%=*}" == "$node" ]]; then
      printf '%s\n' "${pair#*=}"
      return 0
    fi
  done
  return 1
}

dispatch() {
  local action="$1" script
  shift
  script="$ROOT_DIR/scripts/capmox/$action.sh"
  [[ -x "$script" ]] || die "action '$action' is not available (missing $script)"
  exec "$script" "$@"
}

# Print the Kubernetes version for new Machines in the CAPI cluster.
# Unmanaged CAPI has no cluster-wide version field: each MachineDeployment /
# TalosControlPlane stores its own. Prefer the live workers MachineDeployment
# (updated by 'make set-capi-k8s-version'), then any MachineDeployment, then
# the control plane, then env fallbacks. Needs KUBECONFIG set for kubectl.
capi_k8s_version() {
  local cluster="${1:-${CLUSTER_NAME:-${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}}}"
  local ns="${2:-${CAPMOX_NAMESPACE:-capi}}"
  local v=""
  v="$(kubectl -n "$ns" get machinedeployment.cluster.x-k8s.io/"${cluster}-workers" \
    -o jsonpath='{.spec.template.spec.version}' 2>/dev/null || true)"
  if [[ -z "$v" ]]; then
    v="$(kubectl -n "$ns" get machinedeployments.cluster.x-k8s.io -o json 2>/dev/null |
      jq -r '.items[0].spec.template.spec.version // empty' 2>/dev/null || true)"
  fi
  if [[ -z "$v" ]]; then
    v="$(kubectl -n "$ns" get taloscontrolplane.cluster.x-k8s.io/"${cluster}-control-plane" \
      -o jsonpath='{.spec.version}' 2>/dev/null || true)"
  fi
  if [[ -z "$v" ]]; then
    v="${CAPMOX_KUBERNETES_VERSION:-${TALOS_K8S_VERSION:-1.37.4}}"
  fi
  [[ "$v" == v* ]] || v="v$v"
  printf '%s\n' "$v"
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
