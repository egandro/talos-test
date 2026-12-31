#!/usr/bin/env bash
# Show Tuppr upgrade status and node Kubernetes versions.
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

TUPPR_NAMESPACE="${TUPPR_NAMESPACE:-system-upgrade}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
command -v jq >/dev/null 2>&1 || die "required command not found: jq"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

echo "=== Tuppr upgrades ==="
kubectl -n "$TUPPR_NAMESPACE" get kubernetesupgrades,talosupgrades -o wide 2>/dev/null ||
  echo "no upgrades in namespace $TUPPR_NAMESPACE"

for kind in kubernetesupgrades talosupgrades; do
  if ! kubectl get crd "$kind.tuppr.home-operations.com" >/dev/null 2>&1; then
    continue
  fi
  kubectl -n "$TUPPR_NAMESPACE" get "$kind" -o json 2>/dev/null | jq -r '
    .items[]? |
    "\(.kind)/\(.metadata.name): phase=\(.status.phase // "-") current=\(.status.currentVersion // "-") target=\(.status.targetVersion // "-") ready=\([.status.conditions[]? | select(.type == "Ready") | .status] | first // "-")" +
    (if (.status.message // "") != "" then " msg=\(.status.message)" else "" end)
  '
done

echo
echo "=== KubernetesUpgrade / TalosUpgrade status ==="
for kind in kubernetesupgrades talosupgrades; do
  if ! kubectl get crd "$kind.tuppr.home-operations.com" >/dev/null 2>&1; then
    continue
  fi
  echo "-- $kind --"
  kubectl -n "$TUPPR_NAMESPACE" get "$kind" -o wide 2>/dev/null || echo "none"
done

echo
echo "=== Nodes (Kubernetes kubelet + Talos OS versions) ==="
kubectl get nodes -o custom-columns='NAME:.metadata.name,STATUS:.status.conditions[-1].status,KUBELET:.status.nodeInfo.kubeletVersion,TALOS:.status.nodeInfo.osImage' || true

echo
echo "=== Conditions ==="
for kind in kubernetesupgrades talosupgrades; do
  if ! kubectl get crd "$kind.tuppr.home-operations.com" >/dev/null 2>&1; then
    continue
  fi
  kubectl -n "$TUPPR_NAMESPACE" get "$kind" -o json 2>/dev/null | jq -r '
    .items[]? |
    .kind as $k | .metadata.name as $n |
    (.status.conditions // [])[]? |
    "\($k)/\($n): \(.type)=\(.status) \(.reason // "") \(.message // "")"
  '
done

echo
echo "=== Jobs / pods ==="
kubectl -n "$TUPPR_NAMESPACE" get jobs,pods 2>/dev/null || true

echo
problems=()
echo "=== Stuck / unhealthy nodes ==="
bad_nodes="$(kubectl get nodes -o json 2>/dev/null | jq -r '
  .items[]? |
  select(([.status.conditions[]? | select(.type == "Ready") | .status] | first) != "True") |
  "Node \(.metadata.name): NotReady"
')"
if [[ -n "$bad_nodes" ]]; then
  printf '%s\n' "$bad_nodes"
  problems+=("unhealthy Nodes present")
else
  echo "all Nodes Ready"
fi

echo
echo "=== Tuppr upgrades ==="
both_done=true
for kind in kubernetesupgrades talosupgrades; do
  if ! kubectl get crd "$kind.tuppr.home-operations.com" >/dev/null 2>&1; then
    continue
  fi
  lines="$(kubectl -n "$TUPPR_NAMESPACE" get "$kind" -o json 2>/dev/null | jq -r '
    .items[]? |
    .kind as $k | .metadata.name as $n |
    (.status.phase // "") as $p |
    (.status.currentVersion // "") as $c |
    (.status.targetVersion // "") as $t |
    "\($k)/\($n): " +
    (if $p == "Completed" and $c == $t and $t != "" then "DONE 100% (\($c))"
     elif $p == "Failed" then "FAILED (\($c) -> \($t))"
     elif $p == "" then "not started/unknown"
     else "IN PROGRESS phase=\($p) current=\($c) target=\($t)" end)
  ')"
  if [[ -n "$lines" ]]; then
    printf '%s\n' "$lines"
    if grep -qv 'DONE 100%' <<<"$lines"; then
      both_done=false
      problems+=("Tuppr $kind not Completed")
    fi
  fi
done
if $both_done; then
  echo "all Tuppr upgrades Completed (or none present)"
fi

echo
if ((${#problems[@]} > 0)); then
  echo "STOP: not safe to continue with tuppr-k8s/tuppr-talos:" >&2
  for p in "${problems[@]}"; do echo "  - $p" >&2; done
  echo "DO NOT continue until the problems above are resolved." >&2
  exit 1
fi

echo "OK: upgrades Completed, nodes Ready."
exit 0
