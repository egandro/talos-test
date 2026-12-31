#!/usr/bin/env bash
# Apply a tuppr KubernetesUpgrade or TalosUpgrade to the workload cluster.
#
#   update-cluster.sh --k8s   # KubernetesUpgrade (TUPPR_KUBERNETES_VERSION)
#   update-cluster.sh --talos # TalosUpgrade (TUPPR_TALOS_VERSION)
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
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") --k8s|--talos

Apply a tuppr upgrade resource:
  --k8s    KubernetesUpgrade 'kubernetes' to TUPPR_KUBERNETES_VERSION
  --talos  TalosUpgrade 'cluster' to TUPPR_TALOS_VERSION

Versions are exact targets (a leading 'v' is added if missing). Tuppr does not
enforce Talos's sequential minor-version upgrade path; choose valid targets.
Watch:
  kubectl --kubeconfig $KUBECONFIG_FILE -n $TUPPR_NAMESPACE get talosupgrades,kubernetesupgrades -w
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1 (use --k8s or --talos)" >&2; exit 1 ;;
esac

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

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
fi
