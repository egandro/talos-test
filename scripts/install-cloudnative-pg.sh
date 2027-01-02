#!/usr/bin/env bash
# Install CloudNativePG (alternative PostgreSQL, isolated from GitLab) on
# dedicated Talos nodes: one 1-replica CAPMOX MachineDeployment pinned to each
# PVE node in CNPG_PVES (allowedNodes), Proxmox CSI local-zfs storage, a CNPG
# Cluster with CNPG_INSTANCES_PER_PVE instances per PVE node, PodMonitoring
# and the official CloudNativePG Grafana dashboard.
# --uninstall removes cluster, dashboard, operator and the pinned nodes.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"
root_dir="$ROOT_DIR"

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
NAMESPACE="${CAPMOX_NAMESPACE:-capi}"
CNPG_NAMESPACE="${CNPG_NAMESPACE:-cnpg}"
CNPG_SYSTEM_NAMESPACE="${CNPG_SYSTEM_NAMESPACE:-cnpg-system}"
CNPG_CHART_VERSION="${CNPG_CHART_VERSION:-0.30.0}"
CNPG_CLUSTER_NAME="${CNPG_CLUSTER_NAME:-cnpg}"
CNPG_INSTANCES_PER_PVE="${CNPG_INSTANCES_PER_PVE:-1}"
CNPG_PVES="${CNPG_PVES:-pve1 pve2 pve3}"
CNPG_NODE_CORES="${CNPG_NODE_CORES:-2}"
CNPG_NODE_MEMORY_MB="${CNPG_NODE_MEMORY_MB:-2048}"
CNPG_NODE_DISK_GB="${CNPG_NODE_DISK_GB:-32}"
CNPG_STORAGE_CLASS="${CNPG_STORAGE_CLASS:-local-zfs}"
CNPG_STORAGE_GB="${CNPG_STORAGE_GB:-5}"
CNPG_IMAGE="${CNPG_IMAGE:-ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie}"
CNPG_ADMIN_PASSWORD="${CNPG_ADMIN_PASSWORD:-cnpg-admin-changeme}"

TEMPLATE_STORAGE="${TALOS_TEMPLATE_STORAGE:-local-zfs}"
TEMPLATE_TAGS="${TALOS_TEMPLATE_TAGS:-capi,talos,template,qemu}"
CAPMOX_CAPI_POOL="${CAPMOX_CAPI_POOL:-capi}"
VMID_START="${CAPMOX_VMID_START:-30000}"
VMID_END="${CAPMOX_VMID_END:-30099}"
NAT_BRIDGE="${CAPMOX_BRIDGE_NAT:-vmbr0}"
LAB_BRIDGE="${CAPMOX_BRIDGE_LAB:-vmbr1}"
FABRIC_BRIDGE="${CAPMOX_BRIDGE_FABRIC:-vmbr2}"
NAT_POOL="${CLUSTER_NAME}-nat"
FABRIC_POOL="${CAPMOX_FABRIC_POOL_NAME:-${CLUSTER_NAME}-fabric}"
BOOTSTRAP_TEMPLATE="${CLUSTER_NAME}-worker"
REGION="${PROXMOX_CSI_REGION:-lab}"

MATCH_TAGS_YAML=""
for tag in ${TEMPLATE_TAGS//,/ }; do
  MATCH_TAGS_YAML+="          - ${tag}"$'\n'
done

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
CNPG_DASHBOARD_ID="${CNPG_DASHBOARD_ID:-20417}"
DASHBOARD_FILE="$RENDERED_DIR/cloudnative-pg.json"

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
command -v jq >/dev/null 2>&1 || die "required command not found: jq"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

read -r -a PVE_LIST <<<"${CNPG_PVES//,/ }"
((${#PVE_LIST[@]} > 0)) || die "CNPG_PVES is empty"
[[ "$CNPG_INSTANCES_PER_PVE" =~ ^[0-9]+$ ]] && ((CNPG_INSTANCES_PER_PVE >= 1)) ||
  die "CNPG_INSTANCES_PER_PVE must be >= 1"
CNPG_INSTANCES=$(( ${#PVE_LIST[@]} * CNPG_INSTANCES_PER_PVE ))

md_name() { printf '%s-cnpg-%s\n' "$CLUSTER_NAME" "$1"; }

if [[ "${1:-}" == "--uninstall" ]]; then
  log "deleting CNPG Cluster $CNPG_CLUSTER_NAME and namespace $CNPG_NAMESPACE"
  kubectl delete namespace "$CNPG_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true

  for pve in "${PVE_LIST[@]}"; do
    md="$(md_name "$pve")"
    log "deleting pinned MachineDeployment/ProxmoxMachineTemplate $md ($pve)"
    kubectl -n "$NAMESPACE" delete machinedeployment.cluster.x-k8s.io/"$md" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kubectl -n "$NAMESPACE" delete proxmoxmachinetemplate.infrastructure.cluster.x-k8s.io/"$md" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done

  if command -v helm >/dev/null 2>&1; then
    log "uninstalling CNPG operator"
    helm uninstall cloudnative-pg -n "$CNPG_SYSTEM_NAMESPACE" >/dev/null 2>&1 || true
  fi
  kubectl delete namespace "$CNPG_SYSTEM_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  cat <<EOF2

CloudNativePG removed (cluster, dashboard, operator, pinned nodes).
CRDs (postgresql.cnpg.io) are left in place by Helm.
EOF2
  exit 0
fi

[[ $# -eq 0 ]] || die "usage: $(basename "$0") [--uninstall]"
command -v helm >/dev/null 2>&1 || die "required command not found: helm"

kubectl -n "$NAMESPACE" get cluster "$CLUSTER_NAME" >/dev/null 2>&1 ||
  die "CAPI cluster $NAMESPACE/$CLUSTER_NAME not found; run 'make talos-cluster' first"
kubectl -n "$NAMESPACE" get talosconfigtemplate "$BOOTSTRAP_TEMPLATE" >/dev/null 2>&1 ||
  die "TalosConfigTemplate $NAMESPACE/$BOOTSTRAP_TEMPLATE not found"
kubectl get storageclass "$CNPG_STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass $CNPG_STORAGE_CLASS not found; run 'make proxmox-csi' first"

# Match the cluster's current Kubernetes version (live CAPI objects).
K8S_VERSION="$(capi_k8s_version "$CLUSTER_NAME" "$NAMESPACE")"

# 1. Dedicated Talos node per PVE node, pinned via allowedNodes.
for pve in "${PVE_LIST[@]}"; do
  md="$(md_name "$pve")"
  if kubectl -n "$NAMESPACE" get machinedeployment "$md" >/dev/null 2>&1; then
    log "MachineDeployment $md already exists; reusing"
    continue
  fi
  log "creating pinned MachineDeployment $md (allowedNodes: [$pve], ${CNPG_NODE_CORES} vCPU, ${CNPG_NODE_MEMORY_MB} MiB, disk ${CNPG_NODE_DISK_GB} GiB)"
  kubectl apply -f - <<EOF2
apiVersion: infrastructure.cluster.x-k8s.io/v1alpha2
kind: ProxmoxMachineTemplate
metadata:
  name: ${md}
  namespace: ${NAMESPACE}
spec:
  template:
    spec:
      allowedNodes:
        - ${pve}
      templateSelector:
        matchTags:
${MATCH_TAGS_YAML}        matchPolicy: exact
      vmIDRange:
        start: ${VMID_START}
        end: ${VMID_END}
      format: qcow2
      full: true
      numSockets: 1
      numCores: ${CNPG_NODE_CORES}
      memoryMiB: ${CNPG_NODE_MEMORY_MB}
      pool: ${CAPMOX_CAPI_POOL}
      tags:
        - cnpg
        - ${pve}
      storage: ${TEMPLATE_STORAGE}
      disks:
        bootVolume:
          disk: scsi0
          sizeGb: ${CNPG_NODE_DISK_GB}
      network:
        networkDevices:
          - name: net0
            bridge: ${NAT_BRIDGE}
            model: virtio
            defaultIPv4: false
            ipPoolRef:
              - apiGroup: ipam.cluster.x-k8s.io
                kind: GlobalInClusterIPPool
                name: ${NAT_POOL}
          - name: net1
            bridge: ${LAB_BRIDGE}
            model: virtio
            defaultIPv4: true
          - name: net2
            bridge: ${FABRIC_BRIDGE}
            model: virtio
            defaultIPv4: false
            ipPoolRef:
              - apiGroup: ipam.cluster.x-k8s.io
                kind: GlobalInClusterIPPool
                name: ${FABRIC_POOL}
      checks:
        skipCloudInitStatus: true
      metadataSettings:
        providerIDInjection: true
---
apiVersion: cluster.x-k8s.io/v1beta2
kind: MachineDeployment
metadata:
  name: ${md}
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
        cnpg: "true"
        cnpg-pve: "${pve}"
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
        name: ${md}
EOF2
done

# 2. Wait for the CNPG nodes and label them.
for pve in "${PVE_LIST[@]}"; do
  md="$(md_name "$pve")"
  log "waiting for node of $md on $pve"
  deadline=$((SECONDS + 1200))
  node_name=""
  while :; do
    node_name="$(kubectl -n "$NAMESPACE" get machines -o json 2>/dev/null |
      jq -r --arg p "${md}-" '.items[]? | select(.metadata.name | startswith($p)) | .status.nodeRef.name // empty' |
      head -n1)"
    if [[ -n "$node_name" ]]; then
      ready="$(kubectl get node "$node_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
      [[ "$ready" == "True" ]] && break
    fi
    ((SECONDS < deadline)) || {
      kubectl -n "$NAMESPACE" get machines,proxmoxmachines -o wide || true
      die "timed out waiting for CNPG node on $pve"
    }
    sleep 5
  done
  log "labelling node $node_name (cnpg=true, cnpg-pve=$pve, zone=$pve)"
  kubectl label node "$node_name" cnpg=true "cnpg-pve=$pve" \
    "topology.kubernetes.io/region=$REGION" "topology.kubernetes.io/zone=$pve" \
    --overwrite >/dev/null
done

# 3. CNPG operator + operator PodMonitor.
log "installing CloudNativePG operator chart $CNPG_CHART_VERSION in $CNPG_SYSTEM_NAMESPACE"
helm repo add cloudnative-pg https://cloudnative-pg.github.io/charts --force-update >/dev/null
helm repo update cloudnative-pg >/dev/null
helm upgrade --install cloudnative-pg cloudnative-pg/cloudnative-pg \
  --namespace "$CNPG_SYSTEM_NAMESPACE" \
  --create-namespace \
  --version "$CNPG_CHART_VERSION" \
  --set monitoring.podMonitorEnabled=true \
  --wait --timeout 10m >/dev/null

# 4. CNPG Cluster (isolated namespace, no GitLab integration).
kubectl create namespace "$CNPG_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
if kubectl -n "$CNPG_NAMESPACE" get secret cnpg-superuser >/dev/null 2>&1; then
  log "using existing cnpg-superuser secret"
else
  log "creating cnpg-superuser secret"
  kubectl -n "$CNPG_NAMESPACE" create secret generic cnpg-superuser \
    --from-literal=username=postgres \
    --from-literal=password="$CNPG_ADMIN_PASSWORD" >/dev/null
fi

if (( CNPG_INSTANCES_PER_PVE == 1 )); then
  anti_affinity="required"
else
  anti_affinity="preferred"
fi

log "applying CNPG Cluster $CNPG_CLUSTER_NAME ($CNPG_INSTANCES instances = ${CNPG_INSTANCES_PER_PVE} per PVE x ${#PVE_LIST[@]} PVE nodes, ${CNPG_STORAGE_CLASS}, ${CNPG_STORAGE_GB}Gi each)"
kubectl apply -f - <<EOF2
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: ${CNPG_CLUSTER_NAME}
  namespace: ${CNPG_NAMESPACE}
spec:
  instances: ${CNPG_INSTANCES}
  imageName: ${CNPG_IMAGE}
  superuserSecret:
    name: cnpg-superuser
  storage:
    size: ${CNPG_STORAGE_GB}Gi
    storageClass: ${CNPG_STORAGE_CLASS}
  monitoring:
    enablePodMonitor: true
  resources:
    requests:
      cpu: 250m
      memory: 256Mi
    limits:
      memory: 1Gi
  affinity:
    enablePodAntiAffinity: true
    podAntiAffinityType: ${anti_affinity}
    topologyKey: topology.kubernetes.io/zone
    nodeSelector:
      cnpg: "true"
EOF2

# 5. Grafana dashboard (download + patch, same pattern as other lab services).
mkdir -p "$RENDERED_DIR"
log "downloading CloudNativePG dashboard $CNPG_DASHBOARD_ID"
"$script_dir/download-grafana-dashboard.sh" "$CNPG_DASHBOARD_ID" "$DASHBOARD_FILE" \
  --datasource-uid prometheus
"$script_dir/patch-grafana-dashboard.py" "$CNPG_DASHBOARD_ID" "$DASHBOARD_FILE"

log "creating CloudNativePG dashboard ConfigMap"
kubectl -n "$CNPG_NAMESPACE" create configmap cloudnative-pg-dashboard \
  --from-file=cloudnative-pg.json="$DASHBOARD_FILE" \
  --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null
kubectl -n "$CNPG_NAMESPACE" label configmap cloudnative-pg-dashboard \
  grafana_dashboard=1 --overwrite >/dev/null

log "waiting for CNPG Cluster $CNPG_CLUSTER_NAME to become Ready"
kubectl -n "$CNPG_NAMESPACE" wait --for=condition=Ready "cluster.postgresql.cnpg.io/${CNPG_CLUSTER_NAME}" --timeout=15m

cat <<EOF2

CloudNativePG is ready.

  Operator:  ${CNPG_SYSTEM_NAMESPACE} (chart ${CNPG_CHART_VERSION})
  Cluster:   ${CNPG_NAMESPACE}/${CNPG_CLUSTER_NAME} (${CNPG_INSTANCES} instances)
  Read-write: ${CNPG_CLUSTER_NAME}-rw.${CNPG_NAMESPACE}.svc.cluster.local:5432
  Read-only:  ${CNPG_CLUSTER_NAME}-ro.${CNPG_NAMESPACE}.svc.cluster.local:5432
  Storage:   ${CNPG_STORAGE_CLASS}, ${CNPG_STORAGE_GB}Gi per instance (Proxmox CSI)
  Secret:    ${CNPG_NAMESPACE}/cnpg-superuser (user: postgres)
  Monitoring: PodMonitors + Grafana dashboard "CloudNativePG"

Uninstall with:

  make cloudnative-pg-remove
EOF2
