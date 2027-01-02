#!/usr/bin/env bash
# Install the Valkey Operator and an isolated ValkeyCluster test (namespace
# valkey-op, 1 shard x N replicas, cephfs PVCs) on the existing workers, with
# MetalLB LoadBalancer, PodMonitor and Grafana dashboard.
# --uninstall removes cluster, dashboard, monitor, service, operator.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"

OPERATOR_NAMESPACE="${VALKEY_OPERATOR_NAMESPACE:-valkey-operator-system}"
OPERATOR_CHART_VERSION="${VALKEY_OPERATOR_CHART_VERSION:-0.10.1}"
NAMESPACE="$OPERATOR_NAMESPACE"
CLUSTER_NAME="${VALKEY_OP_CLUSTER_NAME:-ha}"
SHARDS="${VALKEY_OP_SHARDS:-1}"
REPLICAS_PER_SHARD="${VALKEY_OP_REPLICAS_PER_SHARD:-2}"
STORAGE_CLASS="${VALKEY_OP_STORAGE_CLASS:-${WORKLOAD_STORAGE_CLASS:-cephfs}}"
STORAGE_GB="${VALKEY_OP_STORAGE_GB:-2}"
PASSWORD="${VALKEY_OP_PASSWORD:-valkey-op-changeme}"
LB_IP="${VALKEY_OP_LOADBALANCER_IP:?set VALKEY_OP_LOADBALANCER_IP in env.sample/.env}"
HOSTNAME="${VALKEY_OP_HOSTNAME:-valkey-ha.lab.home.arpa}"
DASHBOARD_ID="${VALKEY_OP_DASHBOARD_ID:-24733}"
AUTH_SECRET="valkey-op-auth"
LB_SERVICE="valkey-ha-lb"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
DASHBOARD_FILE="$RENDERED_DIR/valkey-op-dashboard.json"
OPERATOR_DASHBOARD_FILE="$root_dir/config/grafana-dashboards/valkey-operator.json"

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
command -v helm >/dev/null 2>&1 || die "required command not found: helm"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  log "deleting ValkeyCluster test and operator from $OPERATOR_NAMESPACE"
  kubectl -n "$OPERATOR_NAMESPACE" delete valkeycluster "$CLUSTER_NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  helm uninstall valkey-operator -n "$OPERATOR_NAMESPACE" >/dev/null 2>&1 || true
  kubectl delete namespace "$OPERATOR_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  cat <<EOF2

Valkey Operator test removed (cluster, dashboard, PodMonitor, LoadBalancer, operator).
CRDs (valkey.io) are left in place by Helm.
EOF2
  exit 0
fi
[[ $# -eq 0 ]] || die "usage: $(basename "$0") [--uninstall]"

kubectl get storageclass "$STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass $STORAGE_CLASS not found; run 'make cephfs-csi' first"

log "installing Valkey Operator chart $OPERATOR_CHART_VERSION in $OPERATOR_NAMESPACE"
helm repo add valkey https://valkey.io/valkey-helm/ --force-update >/dev/null
helm repo update valkey >/dev/null
helm upgrade --install valkey-operator valkey/valkey-operator \
  --namespace "$OPERATOR_NAMESPACE" \
  --create-namespace \
  --version "$OPERATOR_CHART_VERSION" \
  --wait --timeout 10m >/dev/null

log "creating operator ServiceMonitor"
kubectl apply -f - >/dev/null <<EOF2
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: valkey-operator
  namespace: ${OPERATOR_NAMESPACE}
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: valkey-operator
  endpoints:
    - port: http
      path: /metrics
EOF2

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
if kubectl -n "$NAMESPACE" get secret "$AUTH_SECRET" >/dev/null 2>&1; then
  log "using existing $NAMESPACE/$AUTH_SECRET secret"
else
  log "creating $NAMESPACE/$AUTH_SECRET secret"
  kubectl -n "$NAMESPACE" create secret generic "$AUTH_SECRET" \
    --from-literal=password="$PASSWORD" >/dev/null
fi

log "applying ValkeyCluster $CLUSTER_NAME (${SHARDS} shard x ${REPLICAS_PER_SHARD} replicas, ${STORAGE_CLASS})"
kubectl apply -f - <<EOF2
apiVersion: valkey.io/v1alpha1
kind: ValkeyCluster
metadata:
  name: ${CLUSTER_NAME}
  namespace: ${NAMESPACE}
spec:
  shards: ${SHARDS}
  replicasPerShard: ${REPLICAS_PER_SHARD}
  persistence:
    size: ${STORAGE_GB}Gi
    storageClassName: ${STORAGE_CLASS}
  exporter:
    enabled: true
  networking:
    perNodeServices: {}
  podMetadata:
    labels:
      valkey-op: "true"
  acl:
    users:
      - name: default
        password:
          secret:
            name: ${AUTH_SECRET}
            keys:
              - password
        permissions: "~* &* +@all"
EOF2

log "waiting for ValkeyCluster $CLUSTER_NAME to become Ready"
kubectl -n "$NAMESPACE" wait --for=condition=Ready "valkeycluster.valkey.io/${CLUSTER_NAME}" --timeout=15m

log "creating LoadBalancer Service $LB_SERVICE ($LB_IP) and PodMonitor"
kubectl apply -f - <<EOF2
apiVersion: v1
kind: Service
metadata:
  name: ${LB_SERVICE}
  namespace: ${NAMESPACE}
  annotations:
    metallb.io/loadBalancerIPs: ${LB_IP}
spec:
  type: LoadBalancer
  selector:
    app.kubernetes.io/name: valkey
    valkey.io/shard-index: "0"
    valkey.io/node-index: "0"
  ports:
    - name: valkey
      port: 6379
      targetPort: 6379
      protocol: TCP
---
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: ${CLUSTER_NAME}-valkey
  namespace: ${NAMESPACE}
  labels:
    valkey-op: "true"
spec:
  selector:
    matchLabels:
      valkey-op: "true"
  podMetricsEndpoints:
    - port: metrics
      path: /metrics
EOF2

mkdir -p "$RENDERED_DIR"
log "downloading Valkey dashboard $DASHBOARD_ID"
"$script_dir/download-grafana-dashboard.sh" "$DASHBOARD_ID" "$DASHBOARD_FILE" \
  --datasource-uid prometheus
"$script_dir/patch-grafana-dashboard.py" "$DASHBOARD_ID" "$DASHBOARD_FILE"

log "creating Valkey dashboard ConfigMap"
kubectl -n "$NAMESPACE" create configmap valkey-op-dashboard \
  --from-file=valkey-op-dashboard.json="$DASHBOARD_FILE" \
  --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null
kubectl -n "$NAMESPACE" label configmap valkey-op-dashboard \
  grafana_dashboard=1 --overwrite >/dev/null

log "creating Valkey Operator dashboard ConfigMap"
[[ -f "$OPERATOR_DASHBOARD_FILE" ]] || die "missing $OPERATOR_DASHBOARD_FILE"
kubectl -n "$NAMESPACE" create configmap valkey-operator-dashboard \
  --from-file=valkey-operator.json="$OPERATOR_DASHBOARD_FILE" \
  --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null
kubectl -n "$NAMESPACE" label configmap valkey-operator-dashboard \
  grafana_dashboard=1 --overwrite >/dev/null

cat <<EOF2

Valkey Operator test is ready.

  Operator:   ${OPERATOR_NAMESPACE} (chart ${OPERATOR_CHART_VERSION})
  Cluster:    ${NAMESPACE}/${CLUSTER_NAME} (${SHARDS} shard x ${REPLICAS_PER_SHARD} replicas)
  Endpoint:   ${HOSTNAME}:6379 (${LB_IP})
  Storage:    ${STORAGE_CLASS}, ${STORAGE_GB}Gi per pod
  Secret:     ${NAMESPACE}/${AUTH_SECRET} (key: password, ACL user: default)
  Monitoring: PodMonitor/ServiceMonitor + Grafana dashboards "Valkey Overview" (${DASHBOARD_ID}) and "Valkey Operator"

Credentials:

  make valkey-op-credentials

Uninstall with:

  make valkey-operator-remove
EOF2
