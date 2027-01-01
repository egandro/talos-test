#!/usr/bin/env bash
# Render and apply the CAPMOX/Talos cluster manifests into the kind bootstrap cluster,
# wait for the workload cluster, and save cluster/kubeconfig + cluster/talosconfig.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

require_cmd curl
require_cmd jq
require_cmd kubectl
require_cmd python3
ensure_tools
ensure_state_dir

kind_exists || die "kind cluster $BOOTSTRAP_CLUSTER_NAME does not exist; run 'make bootstrap' first"
[[ -f "$KIND_KUBECONFIG" ]] || die "missing $KIND_KUBECONFIG; run 'make bootstrap' first"

cluster_exists=false
if kind_kubectl -n "$CAPMOX_NAMESPACE" get cluster "$CAPMOX_CLUSTER_NAME" >/dev/null 2>&1; then
  cluster_exists=true
  existing_available="$(kind_kubectl -n "$CAPMOX_NAMESPACE" get cluster "$CAPMOX_CLUSTER_NAME" \
    -o jsonpath='{range .status.conditions[?(@.type=="Available")]}{.status}{end}' 2>/dev/null || true)"
  if [[ "$existing_available" == "True" ]]; then
    log "cluster $CAPMOX_CLUSTER_NAME is already Available; skipping manifest apply"
    render_and_apply=false
  fi

  # Fail fast if the kind/CAPI state references Proxmox VMs that no longer exist
  # (e.g. after a partial destroy): waiting for Available would never succeed.
  if [[ "$existing_available" != "True" && -n "${PROXMOX_TOKEN:-}" && -n "${PROXMOX_SECRET:-}" ]]; then
    mapfile -t expected_vmids < <(kind_kubectl -n "$CAPMOX_NAMESPACE" get proxmoxmachines -o json |
      jq -r '.items[]? | .spec.virtualMachineID // empty' | sort -n)
    if ((${#expected_vmids[@]} > 0)); then
      api_url="${CAPMOX_PROXMOX_URL:-$PROXMOX_URL}"
      live_json="$(curl -sk --max-time 10 \
        -H "Authorization: PVEAPIToken=${PROXMOX_TOKEN}=${PROXMOX_SECRET}" \
        "${api_url%/}/api2/json/cluster/resources?type=vm" 2>/dev/null || true)"
      if [[ -n "$live_json" ]]; then
        missing=()
        for vmid in "${expected_vmids[@]}"; do
          if ! jq -e --argjson id "$vmid" '.data[]? | select(.vmid == $id)' <<<"$live_json" >/dev/null; then
            missing+=("$vmid")
          fi
        done
        if ((${#missing[@]} > 0)); then
          die "cluster $CAPMOX_CLUSTER_NAME has missing Proxmox VMs (${missing[*]}); run 'make destroy', 'make bootstrap-delete', then 'make bootstrap' and retry"
        fi
      fi
    fi
  fi
fi
render_and_apply="${render_and_apply:-true}"

factory_url="${TALOS_FACTORY_URL:-https://factory.talos.dev}"
if [[ -z "${CAPMOX_TALOS_SCHEMATIC:-}" ]]; then
  if is_true "${TALOS_QEMU_GUEST_AGENT:-true}"; then
    schematic_request='{"customization":{"systemExtensions":{"officialExtensions":["siderolabs/qemu-guest-agent"]}}}'
  else
    schematic_request='{"customization":{}}'
  fi
  log "resolving Talos Image Factory schematic for qemu-guest-agent"
  schematic_response="$(curl -fsS --retry 3 -X POST "$factory_url/schematics" \
    -H 'Content-Type: application/json' --data "$schematic_request")" ||
    die "could not resolve Talos schematic"
  CAPMOX_TALOS_SCHEMATIC="$(jq -r '.id // empty' <<<"$schematic_response")"
  [[ "$CAPMOX_TALOS_SCHEMATIC" =~ ^[0-9a-f]{64}$ ]] ||
    die "unexpected schematic response: $schematic_response"
fi
export CAPMOX_TALOS_SCHEMATIC

if [[ "$render_and_apply" == "true" ]]; then
  log "fetching lab step-ca roots from ${STEPCA_URL}"
  curl -skf --max-time 20 "${STEPCA_URL%/}/roots.pem" -o "$STEPCA_ROOTS_FILE" ||
    die "could not fetch ${STEPCA_URL%/}/roots.pem"
  [[ -s "$STEPCA_ROOTS_FILE" ]] || die "fetched empty CA roots from ${STEPCA_URL}"
  chmod 600 "$STEPCA_ROOTS_FILE"

  log "rendering cluster manifest"
  python3 "$script_dir/render-manifests.py"

  log "applying cluster manifest to kind ($CAPMOX_NAMESPACE/$CAPMOX_CLUSTER_NAME)"
  kind_kubectl apply -f "$RENDERED_MANIFEST"
fi

deadline=$((SECONDS + CAPMOX_WAIT_TIMEOUT))
log "waiting for Cluster $CAPMOX_CLUSTER_NAME to be Available (timeout ${CAPMOX_WAIT_TIMEOUT}s)"
while true; do
  available="$(kind_kubectl -n "$CAPMOX_NAMESPACE" get cluster "$CAPMOX_CLUSTER_NAME" -o jsonpath='{range .status.conditions[?(@.type=="Available")]}{.status}{end}' 2>/dev/null || true)"
  if [[ "$available" == "True" ]]; then
    break
  fi
  if ((SECONDS >= deadline)); then
    kind_kubectl -n "$CAPMOX_NAMESPACE" get cluster,machines,proxmoxmachines,taloscontrolplanes,talosconfigs -o wide || true
    clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
      --kubeconfig "$KIND_KUBECONFIG" --show-conditions all || true
    die "cluster did not become ready within ${CAPMOX_WAIT_TIMEOUT}s"
  fi
  sleep 10
done

log "saving workload kubeconfig to $TARGET_KUBECONFIG"
mkdir -p "$CLUSTER_DIR"
chmod 700 "$CLUSTER_DIR"
umask 077
clusterctl_cmd get kubeconfig "$CAPMOX_CLUSTER_NAME" \
  -n "$CAPMOX_NAMESPACE" --kubeconfig "$KIND_KUBECONFIG" >"$TARGET_KUBECONFIG"
chmod 600 "$TARGET_KUBECONFIG"

log "saving workload talosconfig to $TARGET_TALOSCONFIG"
talosconfig_b64="$(kind_kubectl -n "$CAPMOX_NAMESPACE" get secret "${CAPMOX_CLUSTER_NAME}-talosconfig" \
  -o jsonpath='{.data.talosconfig}' 2>/dev/null || true)"
[[ -n "$talosconfig_b64" ]] || die "secret ${CAPMOX_CLUSTER_NAME}-talosconfig not found in kind"
printf '%s' "$talosconfig_b64" | base64 -d >"$TARGET_TALOSCONFIG"
chmod 600 "$TARGET_TALOSCONFIG"

expected=$((CAPMOX_CONTROL_COUNT + CAPMOX_WORKER_COUNT))
log "waiting for $expected workload nodes to be Ready"
while true; do
  total="$(target_kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')"
  ready="$(target_kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" {n++} END {print n+0}')"
  if ((total >= expected && ready >= expected)); then
    break
  fi
  if ((SECONDS >= deadline)); then
    target_kubectl get nodes -o wide || true
    clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
      --kubeconfig "$KIND_KUBECONFIG" --show-conditions all || true
    die "workload nodes did not become Ready within ${CAPMOX_WAIT_TIMEOUT}s"
  fi
  sleep 10
done
target_kubectl get nodes -o wide

log "cluster is ready"
log "kubeconfig:  $TARGET_KUBECONFIG"
log "talosconfig: $TARGET_TALOSCONFIG"
log "next: $script_dir/talos-pivot.sh"
