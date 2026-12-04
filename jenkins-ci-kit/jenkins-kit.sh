#!/usr/bin/env bash
# ==============================================================================
# jenkins-kit.sh
# Standalone Jenkins CI installer (Helm) & REST API Job Seeder for Kubernetes
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES_DIR="${SCRIPT_DIR}/templates"

# --- Default Configuration ---
ACTION="all"                  # install | seed-job | all | credentials | status
NAMESPACE="jenkins"
DATA_DIR=""                   # Auto-detected if empty
NODE_NAME="$(hostname)"
STORAGE_MODE="rwx"            # rwx | rwo (selects built-in template if --job-xml not set)
JOB_NAME="NGINX-DEMO"
JOB_XML=""
WAIT_SECONDS="180"
UNTIL_READY_UNTIL_TAINT=true
RESTART_CALICO=false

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
                               install      Deploy Jenkins via Helm, PV, Service & RBAC
                               seed-job     Create/update & run a Jenkins job via REST API
                               all          Run 'install' followed by 'seed-job'
                               credentials  Print Jenkins URL, admin username & password
                               status       Check Jenkins pods, PV & NodePort service
  --namespace <ns>           Kubernetes namespace for Jenkins (default: ${NAMESPACE})
  --data-dir <path>          HostPath directory for Jenkins PV (default: \$HOME/jenkinsdir)
  --node-name <name>         Target node hostname for Jenkins PV/pod (default: ${NODE_NAME})
  --mode <rwx|rwo>           Built-in Nginx job template profile (default: ${STORAGE_MODE})
  --job-name <name>          Jenkins job name to create/trigger (default: ${JOB_NAME})
  --job-xml <path>           Custom path to Jenkins job XML template (overrides --mode)
  --wait-seconds <sec>       Seconds to wait for job build completion (default: ${WAIT_SECONDS})
  --keep-taint               Do not remove control-plane NoSchedule taint
  --restart-calico           Restart Calico components before Jenkins install
  -h, --help                 Show this help message

Examples:
  # 1. Install Jenkins & run default RWX Nginx demo pipeline:
  $0 --action all --mode rwx

  # 2. Install Jenkins only (without seeding jobs):
  $0 --action install

  # 3. Seed and run a custom Jenkins XML job on an existing Jenkins instance:
  $0 --action seed-job --job-name MY-APP --job-xml ./my-job.xml --wait-seconds 120

  # 4. Retrieve Jenkins URL & admin credentials:
  $0 --action credentials
EOF
  exit 0
}

# --- Argument Parsing ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --action)         ACTION="$2"; shift 2 ;;
    --namespace)      NAMESPACE="$2"; shift 2 ;;
    --data-dir)       DATA_DIR="$2"; shift 2 ;;
    --node-name)      NODE_NAME="$2"; shift 2 ;;
    --mode)           STORAGE_MODE="$2"; shift 2 ;;
    --job-name)       JOB_NAME="$2"; shift 2 ;;
    --job-xml)        JOB_XML="$2"; shift 2 ;;
    --wait-seconds)   WAIT_SECONDS="$2"; shift 2 ;;
    --keep-taint)     UNTIL_READY_UNTIL_TAINT=false; shift ;;
    --restart-calico) RESTART_CALICO=true; shift ;;
    -h|--help)        usage ;;
    *)                log_error "Unknown option: $1"; usage ;;
  esac
done

# Ensure KUBECONFIG fallback when executed via sudo
if [[ -z "${KUBECONFIG:-}" && -f "/etc/kubernetes/admin.conf" ]]; then
  export KUBECONFIG="/etc/kubernetes/admin.conf"
fi

# Resolve default DATA_DIR safely
if [[ -z "${DATA_DIR}" ]]; then
  REAL_USER="${SUDO_USER:-$(whoami)}"
  USER_HOME="$(getent passwd "${REAL_USER}" | cut -d: -f6)"
  DATA_DIR="${USER_HOME}/jenkinsdir"
fi

# Resolve Job XML path
if [[ -z "${JOB_XML}" ]]; then
  case "${STORAGE_MODE}" in
    rwx) JOB_XML="${TEMPLATES_DIR}/nginx-rwx.xml" ;;
    rwo) JOB_XML="${TEMPLATES_DIR}/nginx-rwo.xml" ;;
    *)   log_error "Invalid --mode '${STORAGE_MODE}'. Must be 'rwx' or 'rwo'."; exit 1 ;;
  esac
fi

# ==============================================================================
# HELPER FUNCTIONS
# ==============================================================================
get_jenkins_port() {
  kubectl get svc jenkins-service -n "${NAMESPACE}" -o jsonpath="{.spec.ports[0].nodePort}"
}

get_jenkins_password() {
  kubectl exec --namespace "${NAMESPACE}" svc/jenkins -c jenkins -- \
    /bin/cat /run/secrets/additional/chart-admin-password
}

# ==============================================================================
# ACTION 1: INSTALL JENKINS VIA HELM
# ==============================================================================
install_jenkins() {
  command -v kubectl >/dev/null 2>&1 || { log_error "kubectl is required."; exit 1; }
  command -v helm >/dev/null 2>&1 || { log_error "helm is required."; exit 1; }

  log_info "1. Adding and updating Jenkins Helm repository..."
  helm repo add jenkins https://charts.jenkins.io --force-update
  helm repo add bitnami https://charts.bitnami.com/bitnami --force-update
  helm repo update >/dev/null

  log_info "2. Preparing local HostPath directory at '${DATA_DIR}'..."
  mkdir -p "${DATA_DIR}"
  chmod 777 "${DATA_DIR}"

  log_info "3. Applying PersistentVolume 'jenkins-pv'..."
  cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: jenkins-pv
spec:
  capacity:
    storage: 10Gi
  volumeMode: Filesystem
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  hostPath:
    path: "${DATA_DIR}"
EOF

  if [[ "${UNTIL_READY_UNTIL_TAINT}" == true ]]; then
    log_info "4. Removing control-plane NoSchedule taint on '${NODE_NAME}' (if present)..."
    kubectl taint nodes "${NODE_NAME}" node-role.kubernetes.io/control-plane:NoSchedule- 2>/dev/null || true
  fi

  if [[ "${RESTART_CALICO}" == true ]]; then
    log_info "Restarting Calico components..."
    kubectl rollout restart deployment/calico-kube-controllers -n kube-system
    kubectl rollout status deployment/calico-kube-controllers -n kube-system --timeout=5m
    kubectl rollout restart daemonset/calico-node -n kube-system
    kubectl rollout status daemonset/calico-node -n kube-system --timeout=5m
  fi

  log_info "5. Installing/upgrading Jenkins via Helm in namespace '${NAMESPACE}'..."
  helm upgrade --install jenkins jenkins/jenkins \
    --namespace "${NAMESPACE}" \
    --create-namespace \
    --set controller.nodeSelector."kubernetes\.io/hostname"="${NODE_NAME}"

  log_info "6. Waiting for Jenkins StatefulSet rollout (up to 15m)..."
  kubectl rollout status statefulset/jenkins -n "${NAMESPACE}" --timeout=15m

  log_info "7. Exposing Jenkins via NodePort Service 'jenkins-service'..."
  cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: jenkins-service
  namespace: "${NAMESPACE}"
spec:
  type: NodePort
  selector:
    app.kubernetes.io/component: jenkins-controller
    app.kubernetes.io/instance: jenkins
  ports:
    - port: 80
      targetPort: 8080
      protocol: TCP
EOF

  log_info "8. Configuring RBAC RoleBinding for Jenkins agent pods..."
  kubectl create rolebinding jenkins-admin-binding \
    --clusterrole=admin \
    --serviceaccount="${NAMESPACE}:default" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -

  chmod -R 777 "${DATA_DIR}" 2>/dev/null || true
  log_info "Jenkins installed and configured successfully!"
}

# ==============================================================================
# ACTION 2: SEED & TRIGGER JOB VIA JENKINS REST API
# ==============================================================================
seed_and_run_job() {
  command -v curl >/dev/null 2>&1 || { log_error "curl is required."; exit 1; }
  command -v jq >/dev/null 2>&1 || { log_error "jq is required."; exit 1; }

  if [[ ! -f "${JOB_XML}" ]]; then
    log_error "Job XML template not found at: ${JOB_XML}"
    exit 1
  fi

  local jenkins_port jenkins_url user password crumb api_token cookie_jar http_status result
  jenkins_port="$(get_jenkins_port)"
  jenkins_url="http://localhost:${jenkins_port}"
  user="admin"
  password="$(get_jenkins_password)"
  COOKIE_JAR="$(mktemp /tmp/jenkins_cookies.XXXXXX)"
  trap 'rm -f "${COOKIE_JAR}"' EXIT

  log_info "1. Waiting for Jenkins API at ${jenkins_url}..."
  until curl -sf -u "${user}:${password}" "${jenkins_url}/api/json" >/dev/null; do
    log_warn "Jenkins API not ready yet, retrying in 5s..."
    sleep 5
  done

  log_info "2. Fetching CSRF crumb & generating API token..."
  crumb=$(curl -fsSL -u "${user}:${password}" \
    --cookie-jar "${COOKIE_JAR}" \
    "${jenkins_url}/crumbIssuer/api/xml?xpath=concat(//crumbRequestField,%22:%22,//crumb)")

  api_token=$(curl -fsSL -u "${user}:${password}" \
    -H "${crumb}" \
    --cookie "${COOKIE_JAR}" \
    -X POST \
    --data "newTokenName=ShellToken-$(date +%s)" \
    "${jenkins_url}/me/descriptorByName/jenkins.security.ApiTokenProperty/generateNewToken" \
    | jq -r '.data.tokenValue')

  if [[ -z "${api_token}" || "${api_token}" == "null" ]]; then
    log_error "Failed to generate Jenkins API token."
    exit 1
  fi

log_info "3. Creating or updating job '${JOB_NAME}'..."
  http_status=$(curl -s -o /dev/null -w "%{http_code}" -u "${user}:${api_token}" \
    "${jenkins_url}/job/${JOB_NAME}/api/json")

  if [[ "${http_status}" -eq 200 ]]; then
    curl -fsSL -X POST -u "${user}:${api_token}" -H "Content-Type: application/xml" \
      --data-binary @"${JOB_XML}" "${jenkins_url}/job/${JOB_NAME}/config.xml"
  else
    curl -fsSL -X POST -u "${user}:${api_token}" -H "Content-Type: application/xml" \
      --data-binary @"${JOB_XML}" "${jenkins_url}/createItem?name=${JOB_NAME}"
  fi

  log_info "4. Triggering build for '${JOB_NAME}'..."
  curl -fsSL -X POST -u "${user}:${api_token}" "${jenkins_url}/job/${JOB_NAME}/build"

  log_info "5. Waiting ${WAIT_SECONDS}s for build execution..."
  sleep "${WAIT_SECONDS}"

  result=$(curl -sf -u "${user}:${api_token}" \
    "${jenkins_url}/job/${JOB_NAME}/lastBuild/api/json" | jq -r '.result // "STILL_RUNNING"')

  log_info "Build status for '${JOB_NAME}': ${result}"
  [[ "${result}" == "SUCCESS" ]] || { log_error "Job failed (${result})."; exit 1; }
  log_info "Jenkins job '${JOB_NAME}' completed successfully!"
}

show_credentials() {
  local port pass node_ip
  port="$(get_jenkins_port)"
  pass="$(get_jenkins_password)"
  node_ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}')"
  [[ -z "${node_ip}" ]] && node_ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"

  echo "=========================================="
  echo "Jenkins URL:      http://${node_ip}:${port}"
  echo "Username:         admin"
  echo "Password:         ${pass}"
  echo "=========================================="
}

show_status() {
  kubectl get pv jenkins-pv 2>/dev/null || true
  kubectl get pods,svc -n "${NAMESPACE}"
}

case "${ACTION}" in
  install)     install_jenkins; show_credentials ;;
  seed-job)    seed_and_run_job ;;
  all)         install_jenkins; seed_and_run_job; show_credentials ;;
  credentials) show_credentials ;;
  status)      show_status ;;
  *)           log_error "Unknown --action '${ACTION}'."; usage ;;
esac
