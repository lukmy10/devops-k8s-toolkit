#!/usr/bin/env bash
# ==============================================================================
# ceph-storage-kit.sh
# Modular, idempotent Rook-Ceph installer & storage configurator (RWX & RWO)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFESTS_DIR="${SCRIPT_DIR}/manifests"

# --- Default Configuration ---
ACTION="install"
ROOK_VERSION="v1.21.0"
STORAGE_MODE="rwx"          # rwx | rwo | both
REPLICA_SIZE="3"
ALLOW_MULTI_NODE="true"
CREATE_DEMO_PVC=true
RWX_NAMESPACE="argocd"
RWO_NAMESPACE="jenkins"

# --- Colors & Logging ---
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --action <action>          Action to perform (default: ${ACTION}):
                               prep-node          Load 'rbd' kernel module persistently (requires root/sudo)
                               install            Install Rook operator, CephCluster, Toolbox & configure storage
                               configure-storage  Configure CephFS/RBD pools, StorageClasses & PVCs only
                               status             Check CephCluster health & StorageClasses
  --rook-version <ver>       Rook release tag (default: ${ROOK_VERSION})
  --mode <rwx|rwo|both>      Storage mode to configure (default: ${STORAGE_MODE})
  --replicas <num>           Ceph pool replication size (default: ${REPLICA_SIZE})
  --single-per-node          Disable allowMultiplePerNode in cluster.yaml (for 3+ dedicated OSD nodes)
  --skip-demo-pvc            Create pools & StorageClasses only (do not create demo PVCs)
  --rwx-ns <namespace>       Target namespace for demo RWX PVC (default: ${RWX_NAMESPACE})
  --rwo-ns <namespace>       Target namespace for demo RWO PVC (default: ${RWO_NAMESPACE})
  -h, --help                 Show this help message

Examples:
  # 1. Prepare kernel module on each node:
  sudo $0 --action prep-node

  # 2. Full Rook-Ceph install with default CephFS (RWX):
  $0 --action install --mode rwx

  # 3. Full install with both RWX & RWO and no demo PVCs:
  $0 --action install --mode both --skip-demo-pvc

  # 4. Check cluster health:
  $0 --action status
EOF
  exit 0
}

# --- Argument Parsing ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --action)          ACTION="$2"; shift 2 ;;
    --rook-version)    ROOK_VERSION="$2"; shift 2 ;;
    --mode)            STORAGE_MODE="$2"; shift 2 ;;
    --replicas)        REPLICA_SIZE="$2"; shift 2 ;;
    --single-per-node) ALLOW_MULTI_NODE="false"; shift ;;
    --skip-demo-pvc)   CREATE_DEMO_PVC=false; shift ;;
    --rwx-ns)          RWX_NAMESPACE="$2"; shift 2 ;;
    --rwo-ns)          RWO_NAMESPACE="$2"; shift 2 ;;
    -h|--help)         usage ;;
    *)                 log_error "Unknown option: $1"; usage ;;
  esac
done

# Ensure KUBECONFIG fallback when executed via sudo
if [[ -z "${KUBECONFIG:-}" && -f "/etc/kubernetes/admin.conf" ]]; then
  export KUBECONFIG="/etc/kubernetes/admin.conf"
fi

# ==============================================================================
# ACTION 1: PREPARE NODE KERNEL MODULE (RBD)
# ==============================================================================
prep_node_rbd() {
  if [[ "$(id -u)" -ne 0 ]]; then
    log_error "--action prep-node requires root privileges (use sudo)."
    exit 1
  fi

  log_info "Loading 'rbd' kernel module..."
  modprobe rbd

  if ! lsmod | grep -i rbd; then
    log_error "RBD kernel module failed to load!"
    exit 1
  fi

  echo "rbd" > /etc/modules-load.d/rbd.conf
  log_info "RBD kernel module loaded and persisted in /etc/modules-load.d/rbd.conf."
}

# ==============================================================================
# ACTION 2: INSTALL ROOK OPERATOR & CEPH CLUSTER
# ==============================================================================
install_rook_cluster() {
  command -v kubectl >/dev/null 2>&1 || { log_error "kubectl is required."; exit 1; }
  command -v git >/dev/null 2>&1 || { log_error "git is required."; exit 1; }

  local work_dir
  WORK_DIR="$(mktemp -d /tmp/rook-deploy.XXXXXX)"
  trap 'rm -rf "${WORK_DIR:-}"' EXIT

  log_info "Cloning Rook (${ROOK_VERSION}) into temporary workspace..."
  git clone --depth 1 --single-branch --branch "${ROOK_VERSION}" \
    https://github.com/rook/rook.git "${WORK_DIR}/rook" >/dev/null 2>&1

  local examples_dir="${WORK_DIR}/rook/deploy/examples"

  log_info "Applying Rook CRDs, common resources, and CSI operator..."
  kubectl apply -f "${examples_dir}/crds.yaml" \
                -f "${examples_dir}/common.yaml" \
                -f "${examples_dir}/csi-operator.yaml"

  log_info "Waiting for CephCluster CRD to be established..."
  kubectl wait --for=condition=Established crd/cephclusters.ceph.rook.io --timeout=60s

  log_info "Deploying Rook-Ceph operator..."
  kubectl apply -f "${examples_dir}/operator.yaml"
  kubectl wait --namespace rook-ceph \
    --for=condition=available deployment/rook-ceph-operator \
    --timeout=300s

  if [[ "${ALLOW_MULTI_NODE}" == "true" ]]; then
    log_info "Enabling allowMultiplePerNode: true in cluster.yaml..."
    sed -i 's/allowMultiplePerNode: false/allowMultiplePerNode: true/' "${examples_dir}/cluster.yaml"
  fi

  log_info "Applying CephCluster manifest..."
  kubectl apply -f "${examples_dir}/cluster.yaml"

  log_info "Waiting for CephCluster to reach Ready state (this may take several minutes)..."
  kubectl wait --for=condition=Ready cephcluster --all -n rook-ceph --timeout=15m

  log_info "Deploying Rook-Ceph Toolbox..."
  kubectl apply -f "${examples_dir}/toolbox.yaml"
  kubectl -n rook-ceph rollout status deploy/rook-ceph-tools --timeout=5m
}

# ==============================================================================
# ACTION 3: CONFIGURE STORAGE (RWX / RWO)
# ==============================================================================
configure_rwx_storage() {
  log_info "Configuring CephFS Shared Filesystem (RWX, replicas: ${REPLICA_SIZE})..."
  sed "s/size: 3/size: ${REPLICA_SIZE}/g" "${MANIFESTS_DIR}/cephfilesystem.yaml" | kubectl apply -f -
  kubectl apply -f "${MANIFESTS_DIR}/cephstorageclass-rwx.yaml"

  kubectl wait --for=create storageclass/rook-ceph-fs --timeout=30s
  log_info "Waiting for CephFilesystem 'myfs' to become Ready..."
  kubectl wait --for=jsonpath='{.status.phase}'=Ready cephfilesystem/myfs -n rook-ceph --timeout=300s

  if [[ "${CREATE_DEMO_PVC}" == true ]]; then
    kubectl get ns "${RWX_NAMESPACE}" >/dev/null 2>&1 || kubectl create ns "${RWX_NAMESPACE}"
    kubectl apply -f "${MANIFESTS_DIR}/pvc-demo-rwx.yaml" -n "${RWX_NAMESPACE}"

    local pvc_name
    pvc_name=$(kubectl apply -f "${MANIFESTS_DIR}/pvc-demo-rwx.yaml" -n "${RWX_NAMESPACE}" --dry-run=client -o jsonpath='{.metadata.name}')
    log_info "Waiting for RWX PVC '${pvc_name}' in namespace '${RWX_NAMESPACE}' to be Bound..."
    kubectl wait --namespace "${RWX_NAMESPACE}" --for=jsonpath='{.status.phase}'=Bound "pvc/${pvc_name}" --timeout=180s
  fi
}

configure_rwo_storage() {
  log_info "Configuring Ceph RBD Block Pool (RWO, replicas: ${REPLICA_SIZE})..."
  sed "s/size: 3/size: ${REPLICA_SIZE}/g" "${MANIFESTS_DIR}/cephblockpool.yaml" | kubectl apply -f -
  kubectl apply -f "${MANIFESTS_DIR}/cephstorageclass-rwo.yaml"

  kubectl wait --for=create storageclass/rook-ceph-block --timeout=30s

  if [[ "${CREATE_DEMO_PVC}" == true ]]; then
    kubectl get ns "${RWO_NAMESPACE}" >/dev/null 2>&1 || kubectl create ns "${RWO_NAMESPACE}"
    kubectl apply -f "${MANIFESTS_DIR}/pvc-demo-rwo.yaml" -n "${RWO_NAMESPACE}"

    local pvc_name
    pvc_name=$(kubectl apply -f "${MANIFESTS_DIR}/pvc-demo-rwo.yaml" -n "${RWO_NAMESPACE}" --dry-run=client -o jsonpath='{.metadata.name}')
    log_info "Waiting for RWO PVC '${pvc_name}' in namespace '${RWO_NAMESPACE}' to be Bound..."
    kubectl wait --namespace "${RWO_NAMESPACE}" --for=jsonpath='{.status.phase}'=Bound "pvc/${pvc_name}" --timeout=180s
  fi
}

configure_storage() {
  case "${STORAGE_MODE}" in
    rwx)  configure_rwx_storage ;;
    rwo)  configure_rwo_storage ;;
    both) configure_rwx_storage; configure_rwo_storage ;;
    *)    log_error "Invalid --mode '${STORAGE_MODE}'. Must be 'rwx', 'rwo', or 'both'."; exit 1 ;;
  esac
}

# ==============================================================================
# ACTION 4: CLUSTER STATUS
# ==============================================================================
check_ceph_status() {
  log_info "Checking StorageClasses..."
  kubectl get sc

  log_info "Checking CephCluster status..."
  kubectl get cephcluster -n rook-ceph

  local toolbox_pod
  toolbox_pod=$(kubectl -n rook-ceph get pod -l app=rook-ceph-tools -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  if [[ -n "${toolbox_pod}" ]]; then
    log_info "Running 'ceph status' inside Toolbox (${toolbox_pod})..."
    kubectl -n rook-ceph exec "${toolbox_pod}" -- ceph status
  else
    log_warn "Toolbox pod not found. Skipping 'ceph status'."
  fi
}

# --- Main Dispatcher ---
case "${ACTION}" in
  prep-node)
    prep_node_rbd
    ;;
  install)
    install_rook_cluster
    configure_storage
    check_ceph_status
    log_info "Rook-Ceph installation & storage configuration completed!"
    ;;
  configure-storage)
    configure_storage
    check_ceph_status
    log_info "Rook-Ceph storage configuration completed!"
    ;;
  status)
    check_ceph_status
    ;;
  *)
    log_error "Unknown --action '${ACTION}'."
    usage
    ;;
esac

