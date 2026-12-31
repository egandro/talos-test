#!/usr/bin/env bash
# WORKAROUND for a CAPMOX v0.9.2 / go-proxmox v0.8.2 bug:
#
#   CAPMOX DeleteVM() calls go-proxmox Cluster.CheckID(vmid), which only
#   recognizes Proxmox's old error text "VM <id> already exists" as "ID in use".
#   On pve-manager >= 9.2.31 the API returns "guest ID <id> is already in use",
#   so CheckID returns an error instead of false; CAPMOX never deletes the VM,
#   the ProxmoxMachine finalizer sticks, and CAPI/TalosControlPlane rollout
#   blocks forever (ControlPlaneIsStable / WaitingForInfrastructureDeletion).
#
# Upstream:
#   - go-proxmox issue #377, fixed by PR #378 (go-proxmox newer than v0.8.2)
#   - CAPMOX issue #972 / #998, dependency bump PR #978 (open at the time)
#
# This script detects ProxmoxMachines with a deletionTimestamp whose VM still
# exists in Proxmox and deletes only that VM through the Proxmox API. CAPMOX's
# next reconcile then sees the VMID free (ErrVMIDFree) and removes its finalizer.
# Remove this workaround once CAPMOX ships with a fixed go-proxmox version.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

CAPMOX_NAMESPACE="${CAPMOX_NAMESPACE:-capi}"
PROXMOX_URL="${PROXMOX_URL:-}"
PROXMOX_TOKEN="${PROXMOX_TOKEN:-}"
PROXMOX_SECRET="${PROXMOX_SECRET:-}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
quiet=false

case "${1:-}" in
  -q|--quiet) quiet=true ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--quiet]

Workaround for CAPMOX v0.9.2 deleting VMs on Proxmox >= 9.2.31:
delete Proxmox VMs belonging to ProxmoxMachines that are stuck in deletion
("guest ID <id> is already in use"), so CAPMOX can clear its finalizer.

Automatically invoked by 'make bootstrap-k8s'.
See go-proxmox #377/#378 and CAPMOX #972/#998/#978.
EOF
    exit 0
    ;;
  "") ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl jq curl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
[[ -n "$PROXMOX_URL" && -n "$PROXMOX_TOKEN" && -n "$PROXMOX_SECRET" ]] ||
  die "PROXMOX_URL / PROXMOX_TOKEN / PROXMOX_SECRET missing in .env"
export KUBECONFIG="$KUBECONFIG_FILE"
PROXMOX_URL="${PROXMOX_URL%/}"

pve_api() { # method path [curl args...]
  local method="$1" path="$2"
  shift 2
  curl -fsSk --max-time 20 -X "$method" \
    -H "Authorization: PVEAPIToken=${PROXMOX_TOKEN}=${PROXMOX_SECRET}" \
    "$@" "${PROXMOX_URL}/api2/json${path}"
}

vm_location() { # vmid -> "node status" or empty
  local vmid="$1"
  pve_api GET "/cluster/resources?type=vm" 2>/dev/null |
    jq -r --argjson id "$vmid" \
      '.data[]? | select(.type == "qemu" and .vmid == $id) | "\(.node) \(.status)"' |
    head -n1
}

repair_vm() { # vmid
  local vmid="$1" loc node status i
  loc="$(vm_location "$vmid" || true)"
  if [[ -z "$loc" ]]; then
    return 0
  fi
  read -r node status <<<"$loc"
  log "CAPMOX bug workaround: deleting stuck VM $vmid on $node (status: $status)"

  if [[ "$status" != "stopped" ]]; then
    pve_api POST "/nodes/${node}/qemu/${vmid}/status/stop" >/dev/null 2>&1 || true
    for i in $(seq 1 30); do
      loc="$(vm_location "$vmid" || true)"
      [[ -z "$loc" ]] && return 0
      read -r _ status <<<"$loc"
      [[ "$status" == "stopped" ]] && break
      sleep 1
    done
  fi

  # Note: skiplock=1 is root-only and fails with the API token; omit it.
  pve_api DELETE "/nodes/${node}/qemu/${vmid}?purge=1&destroy-unreferenced-disks=1" >/dev/null ||
    die "Proxmox API failed to delete stuck VM $vmid on $node"

  for i in $(seq 1 60); do
    [[ -z "$(vm_location "$vmid" || true)" ]] && return 0
    sleep 1
  done
  die "stuck VM $vmid still exists after delete request"
}

mapfile -t stuck < <(
  kubectl -n "$CAPMOX_NAMESPACE" get proxmoxmachines -o json 2>/dev/null |
    jq -r '.items[]? |
      select(.metadata.deletionTimestamp != null) |
      select(.spec.virtualMachineID != null) |
      "\(.metadata.name)\t\(.spec.virtualMachineID)"'
)

repaired=0
for entry in "${stuck[@]}"; do
  [[ -n "$entry" ]] || continue
  IFS=$'\t' read -r name vmid <<<"$entry"
  if [[ -n "$(vm_location "$vmid" || true)" ]]; then
    log "stuck deletion: ProxmoxMachine $name (VM $vmid)"
    repair_vm "$vmid"
    repaired=$((repaired + 1))
  fi
  # Kick CAPMOX out of exponential backoff so it re-reconciles the now-free VMID
  # and removes the finalizer.
  kubectl -n "$CAPMOX_NAMESPACE" annotate proxmoxmachine "$name" \
    "repair-proxmox-hack=$(date -u +%s)" --overwrite >/dev/null 2>&1 || true
done

if ((repaired == 0)) && ! $quiet; then
  echo "no stuck ProxmoxMachine VM deletions found"
fi
