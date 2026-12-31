#!/usr/bin/env bash
# Apply a tuppr KubernetesUpgrade or TalosUpgrade to the workload cluster.
#
#   update-cluster.sh --k8s   # KubernetesUpgrade (TUPPR_KUBERNETES_VERSION)
#   update-cluster.sh --talos # TalosUpgrade (TUPPR_TALOS_VERSION)
#   update-cluster.sh --bootstrap-k8s <version> # CAPI node version for future nodes
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

# Preserve explicit environment/make overrides across env file sourcing.
_env_namespace="${TUPPR_NAMESPACE-}"
_env_talos_version="${TUPPR_TALOS_VERSION-}"
_env_k8s_version="${TUPPR_KUBERNETES_VERSION-}"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

[[ -n "$_env_namespace" ]] && TUPPR_NAMESPACE="$_env_namespace"
[[ -n "$_env_talos_version" ]] && TUPPR_TALOS_VERSION="$_env_talos_version"
[[ -n "$_env_k8s_version" ]] && TUPPR_KUBERNETES_VERSION="$_env_k8s_version"
TUPPR_NAMESPACE="${TUPPR_NAMESPACE:-system-upgrade}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

kind=
case "${1:-}" in
  --k8s|--kubernetes|k8s|kubernetes) kind=kubernetes ;;
  --talos|talos) kind=talos ;;
  --bootstrap-k8s|bootstrap-k8s) kind=bootstrap-k8s ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") --k8s|--talos|--bootstrap-k8s <version>

  --k8s          KubernetesUpgrade 'kubernetes' to TUPPR_KUBERNETES_VERSION
  --talos        TalosUpgrade 'cluster' to TUPPR_TALOS_VERSION
  --bootstrap-k8s <version>
                 Patch CAPI MachineDeployment/TalosControlPlane versions so future
                 nodes bootstrap with <version> (CAPI rolls affected nodes).
                 Falls back to VERSION / BOOTSTRAP_KUBERNETES_VERSION /
                 TALOS_K8S_VERSION.

Versions are exact targets (a leading 'v' is added if missing). Tuppr does not
enforce Talos's sequential minor-version upgrade path; choose valid targets.
Watch:
  kubectl --kubeconfig $KUBECONFIG_FILE -n $TUPPR_NAMESPACE get talosupgrades,kubernetesupgrades -w
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1 (use --k8s, --talos or --bootstrap-k8s)" >&2; exit 1 ;;
esac

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "$kind" == bootstrap-k8s ]]; then
  version="${2:-${VERSION:-${BOOTSTRAP_KUBERNETES_VERSION:-${TALOS_K8S_VERSION:-1.37.1}}}}"
  [[ "$version" == v* ]] || version="v$version"
  ns="${CAPMOX_NAMESPACE:-capi}"

  kubectl get crd machinedeployments.cluster.x-k8s.io >/dev/null 2>&1 ||
    die "CAPI is not installed in the workload cluster yet; run 'make pivot' first"
  mapfile -t mds < <(kubectl -n "$ns" get machinedeployments -o name 2>/dev/null || true)
  mapfile -t tcps < <(kubectl -n "$ns" get taloscontrolplanes -o name 2>/dev/null || true)
  if ((${#mds[@]} == 0 && ${#tcps[@]} == 0)); then
    die "no MachineDeployment or TalosControlPlane found in namespace $ns"
  fi

  for md in "${mds[@]}"; do
    log "patching $md template version -> $version"
    kubectl -n "$ns" patch "$md" --type=merge \
      -p "{\"spec\":{\"template\":{\"spec\":{\"version\":\"$version\"}}}}"
  done
  for tcp in "${tcps[@]}"; do
    log "patching $tcp version -> $version"
    kubectl -n "$ns" patch "$tcp" --type=merge \
      -p "{\"spec\":{\"version\":\"$version\"}}"
  done

  kubectl -n "$ns" get machinedeployments,taloscontrolplanes
  echo
  echo "Future nodes will bootstrap with Kubernetes $version."
  echo "NOTE: changing the MachineDeployment template makes CAPI roll the affected"
  echo "nodes (new Machines are created at $version)."
  echo "For future clusters set the bootstrap Kubernetes version to $version in .env/manifests."

  log "waiting for CAPI rollout to $version (auto-repairing stuck ProxmoxMachine deletions)"
  deadline=$((SECONDS + ${BOOTSTRAP_K8S_TIMEOUT:-1800}))
  while true; do
    # CAPMOX v0.9.2 bug workaround (go-proxmox #377/#378):
    # remove VMs whose ProxmoxMachine deletion is stuck on PVE >= 9.2.31.
    "$script_dir/repair-proxmox-hack.sh" --quiet || true

    machines_json="$(kubectl -n "$ns" get machines -o json 2>/dev/null || echo '{"items":[]}')"
    pms_deleting="$(kubectl -n "$ns" get proxmoxmachines -o json 2>/dev/null |
      jq '[.items[]? | select(.metadata.deletionTimestamp != null)] | length' 2>/dev/null || echo 0)"
    total="$(jq -r '[.items[]? | select((.metadata.deletionTimestamp // "") == "")] | length' <<<"$machines_json")"
    not_done="$(jq -r --arg v "$version" '
      [.items[]? |
        select((.metadata.deletionTimestamp // "") == "") |
        select(.spec.version != $v or
          ([.status.conditions[]? | select(.type == "Ready") | .status] | first) != "True")] |
      length' <<<"$machines_json")"
    if [[ "$pms_deleting" == "0" && "$not_done" == "0" && "$total" -gt 0 ]]; then
      log "CAPI rollout complete: $total Machines at $version"
      break
    fi
    if ((SECONDS >= deadline)); then
      kubectl -n "$ns" get machines,machinedeployments,taloscontrolplanes,proxmoxmachines -o wide || true
      die "timed out waiting for CAPI rollout to $version"
    fi
    sleep 5
  done
  exit 0
fi

case "$kind" in
  kubernetes)
    crd=kubernetesupgrades.tuppr.home-operations.com
    version="${TUPPR_KUBERNETES_VERSION:-v${TALOS_K8S_VERSION:-1.37.1}}"
    ;;
  talos)
    crd=talosupgrades.tuppr.home-operations.com
    version="${TUPPR_TALOS_VERSION:-${TALOS_VERSION:-v1.15.0}}"
    ;;
esac
[[ "$version" == v* ]] || version="v$version"

kubectl get crd "$crd" >/dev/null 2>&1 ||
  die "tuppr CRD $crd not found; run 'make tuppr' first"

if [[ "$kind" == kubernetes ]]; then
  log "applying KubernetesUpgrade kubernetes -> $version in $TUPPR_NAMESPACE"
  kubectl apply -f - <<EOF
apiVersion: tuppr.home-operations.com/v1alpha1
kind: KubernetesUpgrade
metadata:
  name: kubernetes
  namespace: ${TUPPR_NAMESPACE}
spec:
  kubernetes:
    version: ${version}
EOF
  kubectl -n "$TUPPR_NAMESPACE" get kubernetesupgrade kubernetes
  echo
  echo "Watch: kubectl --kubeconfig $KUBECONFIG_FILE -n $TUPPR_NAMESPACE get kubernetesupgrade kubernetes -w"
  echo "Detail: kubectl --kubeconfig $KUBECONFIG_FILE -n $TUPPR_NAMESPACE describe kubernetesupgrade kubernetes"
  echo
  echo "WARNING: KubernetesUpgrade upgrades existing nodes only. New nodes created later"
  echo "from the current CAPI MachineDeployment/Talos bootstrap still use the old"
  echo "Kubernetes bootstrap version instead of $version. Set it for future nodes with:"
  echo "  make bootstrap-k8s VERSION=$version"
else
  log "applying TalosUpgrade cluster -> $version in $TUPPR_NAMESPACE"
  kubectl apply -f - <<EOF
apiVersion: tuppr.home-operations.com/v1alpha1
kind: TalosUpgrade
metadata:
  name: cluster
  namespace: ${TUPPR_NAMESPACE}
spec:
  talos:
    version: ${version}
EOF
  kubectl -n "$TUPPR_NAMESPACE" get talosupgrade cluster
  echo
  echo "Watch: kubectl --kubeconfig $KUBECONFIG_FILE -n $TUPPR_NAMESPACE get talosupgrade cluster -w"
  echo "Detail: kubectl --kubeconfig $KUBECONFIG_FILE -n $TUPPR_NAMESPACE describe talosupgrade cluster"
  echo
  echo "WARNING: TalosUpgrade upgrades existing nodes only. Template ${TALOS_TEMPLATE_VMID:-9000}"
  echo "keeps the old Talos image, so new nodes boot the old version. Rebuild the"
  echo "template for future nodes with:"
  echo "  ./scripts/capmox/create-template.sh --version $version --force"
fi
