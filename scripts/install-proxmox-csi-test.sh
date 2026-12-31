#!/usr/bin/env bash
# Deploy (or remove) a tiny hello-world service backed by a PVC on pve-storage.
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

TEST_NAMESPACE="${PROXMOX_CSI_TEST_NAMESPACE:-pve-storage-test}"
TEST_PVC_SIZE="${PROXMOX_CSI_TEST_PVC_SIZE:-1Gi}"
STORAGE_CLASS="${PROXMOX_CSI_STORAGE_CLASS:-pve-storage}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

mode=install
case "${1:-}" in
  --uninstall) mode=uninstall ;;
  "") ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--uninstall]

Deploy a tiny nginx hello-world service in namespace '${TEST_NAMESPACE}' using a
${TEST_PVC_SIZE} PVC on StorageClass '${STORAGE_CLASS}'. --uninstall removes the
namespace, PVC, PV and the Proxmox disk (reclaimPolicy Delete).
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac

command -v kubectl >/dev/null 2>&1 || { echo "error: required command not found: kubectl" >&2; exit 1; }
[[ -f "$KUBECONFIG_FILE" ]] || { echo "error: missing $KUBECONFIG_FILE; run 'make talos-cluster' first" >&2; exit 1; }
export KUBECONFIG="$KUBECONFIG_FILE"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [[ "$mode" == uninstall ]]; then
  log "removing namespace $TEST_NAMESPACE (PVC/PV/Proxmox disk)"
  kubectl delete namespace "$TEST_NAMESPACE" --ignore-not-found --wait=true
  echo "Test namespace removed."
  exit 0
fi

kubectl get storageclass "$STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass '$STORAGE_CLASS' not found; run 'make proxmox-csi' first"

log "deploying $TEST_NAMESPACE (PVC ${TEST_PVC_SIZE} on ${STORAGE_CLASS})"
kubectl apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${TEST_NAMESPACE}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: hello-data
  namespace: ${TEST_NAMESPACE}
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ${STORAGE_CLASS}
  resources:
    requests:
      storage: ${TEST_PVC_SIZE}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pve-storage-test
  namespace: ${TEST_NAMESPACE}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: pve-storage-test
  template:
    metadata:
      labels:
        app: pve-storage-test
    spec:
      initContainers:
        - name: seed
          image: busybox:1.36
          command:
            - sh
            - -c
            - echo "hello from pve-storage" > /data/index.html
          volumeMounts:
            - name: data
              mountPath: /data
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports:
            - name: http
              containerPort: 80
          readinessProbe:
            httpGet:
              path: /
              port: http
            initialDelaySeconds: 2
            periodSeconds: 5
          volumeMounts:
            - name: data
              mountPath: /usr/share/nginx/html
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: hello-data
---
apiVersion: v1
kind: Service
metadata:
  name: pve-storage-test
  namespace: ${TEST_NAMESPACE}
spec:
  selector:
    app: pve-storage-test
  ports:
    - name: http
      port: 80
      targetPort: http
EOF

log "waiting for PVC to bind"
kubectl -n "$TEST_NAMESPACE" wait --for=jsonpath='{.status.phase}'=Bound pvc/hello-data --timeout=300s

log "waiting for deployment"
kubectl -n "$TEST_NAMESPACE" rollout status deployment/pve-storage-test --timeout=300s

echo
kubectl -n "$TEST_NAMESPACE" get pvc,pods,svc
echo
echo "File stored on the PVC:"
kubectl -n "$TEST_NAMESPACE" exec deploy/pve-storage-test -- cat /usr/share/nginx/html/index.html
echo
echo "View it locally with:"
echo "  kubectl --kubeconfig $KUBECONFIG_FILE -n $TEST_NAMESPACE port-forward svc/pve-storage-test 8080:80"
echo "  curl http://localhost:8080"
echo
echo "Remove the test with: make proxmox-csi-test-remove"
