#!/usr/bin/env bash
# Deploy (or remove) the pve2 local-storage test:
#   - spawns a 1-node CAPMOX MachineDeployment pinned to Proxmox node pve2
#   - creates StorageClass pve2-local-storage (Proxmox storage 'local', zone pve2)
#   - deploys a tiny hello-world nginx pinned to the new node using a 1Gi PVC
# --uninstall removes the namespace/PVC/disk, StorageClass, and the spawned node.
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

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
NAMESPACE="${CAPMOX_NAMESPACE:-capi}"
PROXMOX_NODE="${PVE2_LOCAL_TEST_NODE:-pve2}"
TEST_NAMESPACE="${PVE2_LOCAL_TEST_NAMESPACE:-pve2-local-test}"
STORAGE_CLASS="${PVE2_LOCAL_TEST_STORAGE_CLASS:-pve2-local-storage}"
PVC_SIZE="${PVE2_LOCAL_TEST_PVC_SIZE:-1Gi}"
NODE_CORES="${PVE2_LOCAL_TEST_CORES:-8}"
NODE_MEMORY_MB="${PVE2_LOCAL_TEST_MEMORY_MB:-4096}"
NODE_DISK_GB="${PVE2_LOCAL_TEST_DISK_GB:-32}"

PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"

SOURCE_NODE="${PROXMOX_SOURCENODE:-${PVE_NODE:-${PVE_HOST:-pve1.lab.home.arpa}}}"
SOURCE_NODE="${SOURCE_NODE%%.*}"
# CAPMOX has no CPU-type field; the cloned VM inherits `cpu` from the template.
# Point this at a dedicated template with the desired `cpu:` setting if needed.
TEMPLATE_VMID="${PVE2_LOCAL_TEST_TEMPLATE_VMID:-${TALOS_TEMPLATE_VMID:-${TEMPLATE_VMID:-9000}}}"
REGION="${PROXMOX_CSI_REGION:-lab}"
K8S_VERSION="${CAPMOX_KUBERNETES_VERSION:-v${TALOS_K8S_VERSION:-1.37.1}}"
[[ "$K8S_VERSION" == v* ]] || K8S_VERSION="v$K8S_VERSION"
MACHINE_DEPLOYMENT="${CLUSTER_NAME}-pve2-local"
MACHINE_TEMPLATE="${CLUSTER_NAME}-pve2-local"
BOOTSTRAP_TEMPLATE="${CLUSTER_NAME}-worker"
NAT_POOL="${CLUSTER_NAME}-nat"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

mode=install
case "${1:-}" in
  --uninstall|--remove) mode=uninstall ;;
  "") ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--uninstall]

Spawn a CAPMOX node on Proxmox '$PROXMOX_NODE', create StorageClass '$STORAGE_CLASS'
using Proxmox local storage pinned to zone '$PROXMOX_NODE', and deploy a
hello-world nginx on that node using a ${PVC_SIZE} PVC.

--uninstall removes the PVC/disk, StorageClass, and the spawned node.
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac

command -v kubectl >/dev/null 2>&1 || { echo "error: required command not found: kubectl" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "error: required command not found: jq" >&2; exit 1; }
[[ -f "$KUBECONFIG_FILE" ]] || { echo "error: missing $KUBECONFIG_FILE; run 'make cluster' first" >&2; exit 1; }
export KUBECONFIG="$KUBECONFIG_FILE"

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Resolve the namespace containing the CAPI Cluster (fallback for clusters
# created before CAPMOX_NAMESPACE was changed to capi).
if ! kubectl get cluster "$CLUSTER_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
  found_ns="$(kubectl get clusters.cluster.x-k8s.io -A -o json 2>/dev/null |
    jq -r --arg n "$CLUSTER_NAME" '.items[]? | select(.metadata.name == $n) | .metadata.namespace' | head -n1)"
  if [[ -n "$found_ns" && "$found_ns" != "$NAMESPACE" ]]; then
    warn "cluster $CLUSTER_NAME not in namespace $NAMESPACE; using namespace $found_ns"
    NAMESPACE="$found_ns"
  fi
fi

if [[ "$mode" == uninstall ]]; then
  node_name="$(kubectl get nodes -l pve2-local-test=true -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"

  log "removing namespace $TEST_NAMESPACE (PVC/PV + local Proxmox disk)"
  kubectl delete namespace "$TEST_NAMESPACE" --ignore-not-found --wait=true >/dev/null

  log "removing StorageClass $STORAGE_CLASS"
  kubectl delete storageclass "$STORAGE_CLASS" --ignore-not-found >/dev/null

  log "removing test node MachineDeployment $MACHINE_DEPLOYMENT"
  kubectl -n "$NAMESPACE" delete machinedeployment "$MACHINE_DEPLOYMENT" --ignore-not-found >/dev/null || true
  for _ in $(seq 1 120); do
    left="$(kubectl -n "$NAMESPACE" get machines -o name 2>/dev/null | grep -F "${MACHINE_DEPLOYMENT}-" || true)"
    pm_left="$(kubectl -n "$NAMESPACE" get proxmoxmachines -o name 2>/dev/null | grep -F "${MACHINE_DEPLOYMENT}-" || true)"
    [[ -z "$left" && -z "$pm_left" ]] && break
    sleep 2
  done
  left="$(kubectl -n "$NAMESPACE" get machines -o name 2>/dev/null | grep -F "${MACHINE_DEPLOYMENT}-" || true)"
  pm_left="$(kubectl -n "$NAMESPACE" get proxmoxmachines -o name 2>/dev/null | grep -F "${MACHINE_DEPLOYMENT}-" || true)"
  if [[ -n "$left" || -n "$pm_left" ]]; then
    warn "some test Machine/ProxmoxMachine objects are still present: ${left:-} ${pm_left:-}"
  fi

  log "removing ProxmoxMachineTemplate $MACHINE_TEMPLATE"
  kubectl -n "$NAMESPACE" delete proxmoxmachinetemplate "$MACHINE_TEMPLATE" --ignore-not-found >/dev/null || true

  if [[ -n "$node_name" ]]; then
    log "ensuring node $node_name is removed"
    for _ in $(seq 1 60); do
      kubectl get node "$node_name" >/dev/null 2>&1 || break
      sleep 2
    done
    kubectl delete node "$node_name" --ignore-not-found >/dev/null || true
  fi
  echo "pve2 local-storage test removed."
  exit 0
fi

kubectl -n "$NAMESPACE" get cluster "$CLUSTER_NAME" >/dev/null 2>&1 ||
  die "cluster $CLUSTER_NAME not found; run 'make cluster' first"
kubectl -n "$NAMESPACE" get talosconfigtemplate "$BOOTSTRAP_TEMPLATE" >/dev/null 2>&1 ||
  die "TalosConfigTemplate $NAMESPACE/$BOOTSTRAP_TEMPLATE not found"
kubectl -n csi-proxmox get deployment proxmox-csi-plugin-controller >/dev/null 2>&1 ||
  die "Proxmox CSI plugin not installed; run 'make pve-storage' first"

log "creating ProxmoxMachineTemplate + MachineDeployment for node on $PROXMOX_NODE"
kubectl apply -f - <<EOF
apiVersion: infrastructure.cluster.x-k8s.io/v1alpha2
kind: ProxmoxMachineTemplate
metadata:
  name: ${MACHINE_TEMPLATE}
  namespace: ${NAMESPACE}
spec:
  template:
    spec:
      sourceNode: ${SOURCE_NODE}
      allowedNodes:
        - ${PROXMOX_NODE}
      templateID: ${TEMPLATE_VMID}
      format: qcow2
      full: true
      numSockets: 1
      numCores: ${NODE_CORES}
      memoryMiB: ${NODE_MEMORY_MB}
      pool: capi
      disks:
        bootVolume:
          disk: scsi0
          sizeGb: ${NODE_DISK_GB}
      network:
        networkDevices:
          - name: net0
            bridge: vmbr0
            model: virtio
            defaultIPv4: false
            ipPoolRef:
              - apiGroup: ipam.cluster.x-k8s.io
                kind: GlobalInClusterIPPool
                name: ${NAT_POOL}
          - name: net1
            bridge: vmbr1
            model: virtio
            defaultIPv4: true
      checks:
        skipCloudInitStatus: true
      metadataSettings:
        providerIDInjection: true
---
apiVersion: cluster.x-k8s.io/v1beta2
kind: MachineDeployment
metadata:
  name: ${MACHINE_DEPLOYMENT}
  namespace: ${NAMESPACE}
  labels:
    cluster.x-k8s.io/cluster-name: ${CLUSTER_NAME}
spec:
  clusterName: ${CLUSTER_NAME}
  replicas: 1
  selector:
    matchLabels: {}
  template:
    metadata:
      labels:
        cluster.x-k8s.io/cluster-name: ${CLUSTER_NAME}
        pve2-local-test: "true"
    spec:
      clusterName: ${CLUSTER_NAME}
      version: ${K8S_VERSION}
      bootstrap:
        configRef:
          apiGroup: bootstrap.cluster.x-k8s.io
          kind: TalosConfigTemplate
          name: ${BOOTSTRAP_TEMPLATE}
      infrastructureRef:
        apiGroup: infrastructure.cluster.x-k8s.io
        kind: ProxmoxMachineTemplate
        name: ${MACHINE_TEMPLATE}
EOF

log "waiting for the new node to join"
deadline=$((SECONDS + 1200))
node_name=""
while true; do
  node_name="$(kubectl -n "$NAMESPACE" get machines -o json 2>/dev/null |
    jq -r --arg p "${MACHINE_DEPLOYMENT}-" '.items[]? | select(.metadata.name | startswith($p)) | .status.nodeRef.name // empty' |
    head -n1)"
  if [[ -n "$node_name" ]]; then
    ready="$(kubectl get node "$node_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    [[ "$ready" == "True" ]] && break
  fi
  if ((SECONDS >= deadline)); then
    kubectl -n "$NAMESPACE" get machines,proxmoxmachines -o wide || true
    die "timed out waiting for the new $PROXMOX_NODE node"
  fi
  sleep 5
done
log "new node is $node_name"

log "labelling node $node_name (pve2-local-test=true, zone=$PROXMOX_NODE)"
kubectl label node "$node_name" \
  pve2-local-test=true \
  "topology.kubernetes.io/region=$REGION" \
  "topology.kubernetes.io/zone=$PROXMOX_NODE" \
  --overwrite >/dev/null

log "creating StorageClass $STORAGE_CLASS (Proxmox local storage, zone $PROXMOX_NODE)"
kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${STORAGE_CLASS}
provisioner: csi.proxmox.sinextra.dev
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
parameters:
  csi.storage.k8s.io/fstype: ext4
  storage: local
  ssd: "true"
  storageFormat: qcow2
  discard: "on"
allowedTopologies:
  - matchLabelExpressions:
      - key: topology.kubernetes.io/region
        values:
          - ${REGION}
      - key: topology.kubernetes.io/zone
        values:
          - ${PROXMOX_NODE}
EOF

log "deploying $TEST_NAMESPACE (PVC ${PVC_SIZE} on ${STORAGE_CLASS}, pinned to $node_name)"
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
      storage: ${PVC_SIZE}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pve2-local-test
  namespace: ${TEST_NAMESPACE}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: pve2-local-test
  template:
    metadata:
      labels:
        app: pve2-local-test
    spec:
      nodeSelector:
        pve2-local-test: "true"
      initContainers:
        - name: seed
          image: busybox:1.36
          command:
            - sh
            - -c
            - echo "hello from pve2 local storage" > /data/index.html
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
  name: pve2-local-test
  namespace: ${TEST_NAMESPACE}
spec:
  selector:
    app: pve2-local-test
  ports:
    - name: http
      port: 80
      targetPort: http
EOF

log "waiting for PVC to bind"
kubectl -n "$TEST_NAMESPACE" wait --for=jsonpath='{.status.phase}'=Bound pvc/hello-data --timeout=600s

log "waiting for deployment"
kubectl -n "$TEST_NAMESPACE" rollout status deployment/pve2-local-test --timeout=300s

pod_node="$(kubectl -n "$TEST_NAMESPACE" get pods -l app=pve2-local-test -o jsonpath='{.items[0].spec.nodeName}')"
[[ "$pod_node" == "$node_name" ]] || die "test pod is on $pod_node, expected $node_name"

pv_name="$(kubectl -n "$TEST_NAMESPACE" get pvc/hello-data -o jsonpath='{.spec.volumeName}')"
zone_affinity="$(kubectl get pv "$pv_name" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[?(@.key=="topology.kubernetes.io/zone")].values[0]}')"

echo
kubectl -n "$TEST_NAMESPACE" get pods,pvc -o wide
echo
echo "Node: ${node_name} (Proxmox ${PROXMOX_NODE})"
echo "PV:   ${pv_name} (zone: ${zone_affinity:-unknown})"
echo "File stored on the local PVC:"
kubectl -n "$TEST_NAMESPACE" exec deploy/pve2-local-test -- cat /usr/share/nginx/html/index.html
echo
echo "View it locally with:"
echo "  kubectl --kubeconfig $KUBECONFIG_FILE -n $TEST_NAMESPACE port-forward svc/pve2-local-test 8081:80"
echo "  curl http://localhost:8081"
echo
echo "Remove test + disk + node with: make pve2-local-test-remove"
