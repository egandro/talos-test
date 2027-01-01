#!/usr/bin/env bash
# Install or remove tuppr, the Talos/Kubernetes upgrade controller.
#
# Talos API access prerequisite (control-plane machines only; Talos rejects
# this feature on workers):
#   machine.features.kubernetesTalosAPIAccess with role os:admin and
#   allowedKubernetesNamespaces including TUPPR_NAMESPACE.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

# Preserve explicit environment/make overrides across env file sourcing.
_env_version="${TUPPR_VERSION-}"
_env_namespace="${TUPPR_NAMESPACE-}"
_env_release="${TUPPR_RELEASE-}"
_env_chart="${TUPPR_CHART-}"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

[[ -n "$_env_version" ]] && TUPPR_VERSION="$_env_version"
[[ -n "$_env_namespace" ]] && TUPPR_NAMESPACE="$_env_namespace"
[[ -n "$_env_release" ]] && TUPPR_RELEASE="$_env_release"
[[ -n "$_env_chart" ]] && TUPPR_CHART="$_env_chart"
TUPPR_VERSION="${TUPPR_VERSION:-0.5.18}"
TUPPR_NAMESPACE="${TUPPR_NAMESPACE:-system-upgrade}"
TUPPR_RELEASE="${TUPPR_RELEASE:-tuppr}"
TUPPR_CHART="${TUPPR_CHART:-oci://ghcr.io/home-operations/charts/tuppr}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

mode=install
case "${1:-}" in
  --uninstall|--remove) mode=uninstall ;;
  "") ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--uninstall]

Install tuppr $TUPPR_VERSION into namespace $TUPPR_NAMESPACE from
$TUPPR_CHART.

--uninstall removes the Helm release, upgrade CRDs and namespace.

Prerequisite: control-plane machines must allow role os:admin from namespace
$TUPPR_NAMESPACE via machine.features.kubernetesTalosAPIAccess (Talos rejects
this feature on worker machines).
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "$mode" == uninstall ]]; then
  command -v helm >/dev/null 2>&1 || die "required command not found: helm"
  if helm -n "$TUPPR_NAMESPACE" status "$TUPPR_RELEASE" >/dev/null 2>&1; then
    log "uninstalling tuppr release $TUPPR_RELEASE from $TUPPR_NAMESPACE"
    helm uninstall "$TUPPR_RELEASE" -n "$TUPPR_NAMESPACE" --wait --timeout 5m
  else
    log "tuppr release $TUPPR_RELEASE not found in $TUPPR_NAMESPACE"
  fi
  log "removing namespace $TUPPR_NAMESPACE and tuppr CRDs"
  kubectl delete namespace "$TUPPR_NAMESPACE" --ignore-not-found --wait=true >/dev/null
  kubectl delete crd \
    talosupgrades.tuppr.home-operations.com \
    kubernetesupgrades.tuppr.home-operations.com \
    --ignore-not-found >/dev/null
  echo "tuppr removed."
  exit 0
fi

command -v helm >/dev/null 2>&1 || die "required command not found: helm"

kubectl get nodes >/dev/null 2>&1 || die "cannot reach the cluster with $KUBECONFIG_FILE"

log "installing tuppr $TUPPR_VERSION in namespace $TUPPR_NAMESPACE"
helm upgrade --install "$TUPPR_RELEASE" "$TUPPR_CHART" \
  --namespace "$TUPPR_NAMESPACE" --create-namespace \
  --version "$TUPPR_VERSION" \
  --wait --timeout 10m

kubectl -n "$TUPPR_NAMESPACE" get pods

cat <<EOF

tuppr installed.

Apply upgrades:
  make tuppr-talos   # TalosUpgrade, version TUPPR_TALOS_VERSION
  make tuppr-k8s     # KubernetesUpgrade, version TUPPR_KUBERNETES_VERSION

Watch:
  kubectl --kubeconfig $KUBECONFIG_FILE -n $TUPPR_NAMESPACE get talosupgrades,kubernetesupgrades -w

Requires machine.features.kubernetesTalosAPIAccess on control-plane machines
with role os:admin and namespace $TUPPR_NAMESPACE (see docs/tuppr.md).
EOF
