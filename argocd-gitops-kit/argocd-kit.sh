#!/usr/bin/env bash
# ==============================================================================
# argocd-kit.sh
# Standalone, idempotent Argo CD installer & credentials helper for Kubernetes
# ==============================================================================

set -euo pipefail

# --- Default Configuration ---
ACTION="install"              # install | credentials | status | install-cli
NAMESPACE="argocd"
ARGOCD_VERSION="stable"       # e.g., stable, v2.13.3, v2.14.0
SERVICE_TYPE="NodePort"       # NodePort | ClusterIP | LoadBalancer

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
  --action <action>        Action to perform (default: ${ACTION}):
                             install      Deploy Argo CD, expose service & print credentials
                             credentials  Print Argo CD URLs & initial admin password
                             status       Check Argo CD pods & service status
                             install-cli  Install official 'argocd' CLI binary (requires sudo/root)
  --namespace <ns>         Target Kubernetes namespace (default: ${NAMESPACE})
  --version <ver>          Argo CD manifest version tag (default: ${ARGOCD_VERSION})
  --service-type <type>    Kubernetes Service type: NodePort, ClusterIP, LoadBalancer (default: ${SERVICE_TYPE})
  -h, --help               Show this help message

Examples:
  # 1. Install Argo CD exposed via NodePort:
  $0 --action install

  # 2. Install specific version behind LoadBalancer:
  $0 --action install --version v2.14.0 --service-type LoadBalancer

  # 3. Retrieve Argo CD URLs & initial admin password anytime:
  $0 --action credentials
EOF
  exit 0
}

# --- Argument Parsing ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --action)       ACTION="$2"; shift 2 ;;
    --namespace)    NAMESPACE="$2"; shift 2 ;;
    --version)      ARGOCD_VERSION="$2"; shift 2 ;;
    --service-type) SERVICE_TYPE="$2"; shift 2 ;;
    -h|--help)      usage ;;
    *)              log_error "Unknown option: $1"; usage ;;
  esac
done

# Ensure KUBECONFIG fallback when executed via sudo
if [[ -z "${KUBECONFIG:-}" && -f "/etc/kubernetes/admin.conf" ]]; then
  export KUBECONFIG="/etc/kubernetes/admin.conf"
fi

# ==============================================================================
# ACTION 1: INSTALL ARGOCD
# ==============================================================================
install_argocd() {
  command -v kubectl >/dev/null 2>&1 || { log_error "kubectl is required."; exit 1; }

  local manifest_url="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

  log_info "1. Ensuring namespace '${NAMESPACE}' exists..."
  kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

  log_info "2. Applying Argo CD (${ARGOCD_VERSION}) manifests via server-side apply..."
  kubectl apply -n "${NAMESPACE}" --server-side --force-conflicts -f "${manifest_url}"

  log_info "3. Waiting for argocd-server deployment to become available..."
  kubectl wait --namespace "${NAMESPACE}" \
    --for=condition=available deployment/argocd-server \
    --timeout=300s

  if [[ "${SERVICE_TYPE}" != "ClusterIP" ]]; then
    log_info "4. Patching argocd-server service type to '${SERVICE_TYPE}'..."
    kubectl patch svc argocd-server -n "${NAMESPACE}" -p "{\"spec\": {\"type\": \"${SERVICE_TYPE}\"}}"
  fi

  log_info "5. Waiting for initial admin secret..."
  until kubectl -n "${NAMESPACE}" get secret argocd-initial-admin-secret >/dev/null 2>&1; do
    sleep 2
  done
}

# ==============================================================================
# ACTION 2: PRINT CREDENTIALS & ACCESS URLS
# ==============================================================================
show_credentials() {
  local password internal_ip external_ip local_host_ip node_port
  password=$(kubectl -n "${NAMESPACE}" get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d)

  internal_ip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
  external_ip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}')
  local_host_ip=$(hostname -I | tr ' ' '\n' | grep -v -E '^(127\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|10\.0\.2\.)' | head -n 1 || true)
  node_port=$(kubectl get svc argocd-server -n "${NAMESPACE}" -o jsonpath='{.spec.ports[?(@.port==443)].nodePort}')

  echo "=========================================="
  echo "Argo CD Access Details (namespace: ${NAMESPACE})"
  echo "Username:             admin"
  echo "Admin password:       ${password}"
  if [[ -n "${node_port}" ]]; then
    [[ -n "${external_ip}" ]]   && echo "External Node URL:    https://${external_ip}:${node_port}"
    [[ -n "${internal_ip}" ]]   && echo "Cluster Internal URL: https://${internal_ip}:${node_port}"
    [[ -n "${local_host_ip}" ]] && echo "Host Local URL:       https://${local_host_ip}:${node_port}"
  else
    echo "Service Type:         ${SERVICE_TYPE} (use 'kubectl port-forward svc/argocd-server -n ${NAMESPACE} 8080:443')"
  fi
  echo "=========================================="
}

# ==============================================================================
# ACTION 3: INSTALL ARGOCD CLI
# ==============================================================================
install_argocd_cli() {
  if [[ "$(id -u)" -ne 0 ]]; then
    log_error "--action install-cli requires root privileges (use sudo)."
    exit 1
  fi

  local arch
  case "$(uname -m)" in
    x86_64)  arch="amd64" ;;
    aarch64) arch="arm64" ;;
    *)       log_error "Unsupported architecture: $(uname -m)"; exit 1 ;;
  esac

  local dl_url
  if [[ "${ARGOCD_VERSION}" == "stable" ]]; then
    dl_url="https://github.com/argoproj/argo-cd/releases/latest/download/argocd-linux-${arch}"
  else
    dl_url="https://github.com/argoproj/argo-cd/releases/${ARGOCD_VERSION}/download/argocd-linux-${arch}"
  fi

  tmp_bin="$(mktemp /tmp/argocd-cli.XXXXXX)"
  log_info "Downloading Argo CD CLI (${ARGOCD_VERSION}, ${arch})..."
  curl -fsSL -o "${tmp_bin}" "${dl_url}"
  install -m 555 "${tmp_bin}" /usr/local/bin/argocd
  rm -f "${tmp_bin}"

  log_info "Argo CD CLI installed: $(argocd version --client --short)"
}

# ==============================================================================
# ACTION 4: STATUS
# ==============================================================================
show_status() {
  kubectl get pods,svc -n "${NAMESPACE}"
}

# --- Main Dispatcher ---
case "${ACTION}" in
  install)
    install_argocd
    show_credentials
    ;;
  credentials)
    show_credentials
    ;;
  status)
    show_status
    ;;
  install-cli)
    install_argocd_cli
    ;;
  *)
    log_error "Unknown --action '${ACTION}'."
    usage
    ;;
esac

