#!/usr/bin/env bash
# ==============================================================================
# k8s-bootstrapper.sh
# Universal, idempotent Kubernetes node bootstrapper (Control Plane & Worker)
# Includes optional Calico CNI, Helm installation, and control-plane untainting.
# ==============================================================================

set -euo pipefail

# --- Default Configuration ---
ROLE=""
K8S_VERSION="v1.35"
CALICO_VERSION="v3.28.0"
POD_CIDR="10.244.0.0/16"
TARGET_USER="${TARGET_USER:-${SUDO_USER:-$(whoami)}}"
JOIN_CMD=""
INSTALL_CALICO=false
INSTALL_HELM=false
UNTAINT_CONTROL_PLANE=false
RESET_NODE=false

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
Usage: sudo $0 --role <control-plane|worker> [OPTIONS]

Required:
  --role <role>              Node role: 'control-plane' or 'worker'

Options:
  --k8s-version <ver>        Kubernetes minor version (default: ${K8S_VERSION})
  --pod-cidr <cidr>          Pod network CIDR for control-plane (default: ${POD_CIDR})
  --user <username>          Local user to receive kubeconfig (default: ${TARGET_USER})
  --install-calico           Install Calico CNI on control-plane
  --calico-version <ver>     Calico manifest version (default: ${CALICO_VERSION})
  --install-helm             Install Helm 3 CLI
  --untaint-control-plane    Remove control-plane NoSchedule taint (for 1- or 2-node clusters)
  --join-cmd "<cmd>"         Full 'kubeadm join ...' command (optional for worker)
  --reset                    Reset kubeadm state, clean CNI & iptables, and exit
  -h, --help                 Show this help message

Examples:
  # Full Control Plane (2-node cluster ready) with Calico CNI, Helm & untaint:
  sudo $0 --role control-plane --install-calico --install-helm --untaint-control-plane

  # Prepare Worker Node only (e.g., for Ansible join task):
  sudo $0 --role worker

  # Prepare & immediately join Worker Node:
  sudo $0 --role worker --join-cmd "kubeadm join 10.0.0.10:6443 --token ..."
EOF
  exit 0
}

# --- Argument Parsing ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --role)                  ROLE="$2"; shift 2 ;;
    --k8s-version)           K8S_VERSION="$2"; shift 2 ;;
    --calico-version)        CALICO_VERSION="$2"; shift 2 ;;
    --pod-cidr)              POD_CIDR="$2"; shift 2 ;;
    --user)                  TARGET_USER="$2"; shift 2 ;;
    --join-cmd)              JOIN_CMD="$2"; shift 2 ;;
    --install-calico)        INSTALL_CALICO=true; shift ;;
    --install-helm)          INSTALL_HELM=true; shift ;;
    --untaint-control-plane) UNTAINT_CONTROL_PLANE=true; shift ;;
    --reset)                 RESET_NODE=true; shift ;;
    -h|--help)               usage ;;
    *)                       log_error "Unknown option: $1"; usage ;;
  esac
done

# --- Root Check ---
if [[ "$(id -u)" -ne 0 ]]; then
  log_error "Execute this script with sudo or as root."
  exit 1
fi

# --- Reset Function ---
reset_kubernetes_node() {
  log_warn "Resetting Kubernetes node state..."
  kubeadm reset -f || true
  rm -rf /etc/cni/net.d /etc/kubernetes /var/lib/etcd /var/lib/calico /var/run/calico
  iptables -F && iptables -t nat -F && iptables -t mangle -F && iptables -X
  ip link delete cni0 2>/dev/null || true
  ip link delete flannel.1 2>/dev/null || true
  ip link delete tunl0 2>/dev/null || true
  systemctl restart containerd 2>/dev/null || true
  log_info "Node reset completed cleanly."
  exit 0
}

if [[ "${RESET_NODE}" == true ]]; then
  reset_kubernetes_node
fi

# --- Input Validation ---
if [[ "${ROLE}" != "control-plane" && "${ROLE}" != "worker" ]]; then
  log_error "Invalid or missing --role. Must be 'control-plane' or 'worker'."
  usage
fi

[[ "${K8S_VERSION}" != v* ]] && K8S_VERSION="v${K8S_VERSION}"
[[ "${CALICO_VERSION}" != v* ]] && CALICO_VERSION="v${CALICO_VERSION}"

# ==============================================================================
# COMMON NODE PREPARATION (CONTROL-PLANE & WORKER)
# ==============================================================================

log_info "0. Disabling unattended-upgrades & ensuring clean dpkg state..."
systemctl stop unattended-upgrades.service 2>/dev/null || true
systemctl disable unattended-upgrades.service 2>/dev/null || true

while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1; do
  log_warn "Waiting for apt/dpkg locks to be released..."
  sleep 2
done
dpkg --configure -a

log_info "1. Configuring kernel modules (overlay, br_netfilter)..."
cat <<EOF > /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

log_info "2. Configuring sysctl networking parameters..."
cat <<EOF > /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null

log_info "3. Installing and configuring containerd..."
apt-get -o DPkg::Lock::Timeout=300 update -qq
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq containerd

mkdir -p /etc/containerd
if [[ ! -f /etc/containerd/config.toml ]] || ! grep -q "SystemdCgroup = true" /etc/containerd/config.toml; then
  containerd config default > /etc/containerd/config.toml
  sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
  systemctl restart containerd.service
fi
systemctl enable containerd.service >/dev/null
systemctl is-active --quiet containerd.service

log_info "4. Disabling swap..."
swapoff -a
sed -i '/ swap / s/^\([^#]\)/#\1/g' /etc/fstab

log_info "5. Installing Kubernetes packages (${K8S_VERSION}) from pkgs.k8s.io..."
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq \
  apt-transport-https ca-certificates curl gpg conntrack

mkdir -p /etc/apt/keyrings && chmod 755 /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list

apt-get -o DPkg::Lock::Timeout=300 update -qq
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl >/dev/null

if [[ "${INSTALL_HELM}" == true ]]; then
  if ! command -v helm &>/dev/null; then
    log_info "Installing Helm..."
    curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
  else
    log_warn "Helm already installed ($(helm version --short)). Skipping..."
  fi
fi

# ==============================================================================
# ROLE-SPECIFIC EXECUTION
# ==============================================================================

if [[ "${ROLE}" == "control-plane" ]]; then
  log_info "6. Initializing Kubernetes Control Plane (CIDR: ${POD_CIDR})..."
  if [[ -f "/etc/kubernetes/manifests/kube-apiserver.yaml" ]]; then
    log_warn "kubeadm init already executed (kube-apiserver.yaml exists). Skipping..."
  else
    kubeadm config images pull
    kubeadm init --pod-network-cidr="${POD_CIDR}"
    log_info "kubeadm init completed successfully."
  fi

  export KUBECONFIG=/etc/kubernetes/admin.conf

  log_info "7. Configuring kubeconfig for user '${TARGET_USER}'..."
  if id "${TARGET_USER}" &>/dev/null; then
    USER_HOME=$(getent passwd "${TARGET_USER}" | cut -d: -f6)
    mkdir -p "${USER_HOME}/.kube"
    cp -f /etc/kubernetes/admin.conf "${USER_HOME}/.kube/config"
    chown -R "${TARGET_USER}:${TARGET_USER}" "${USER_HOME}/.kube"
    log_info "Kubeconfig configured at ${USER_HOME}/.kube/config"
  else
    log_warn "User '${TARGET_USER}' does not exist. Skipping kubeconfig copy."
  fi

  if [[ "${UNTAINT_CONTROL_PLANE}" == true ]]; then
    log_info "Removing control-plane NoSchedule taint to allow workload scheduling..."
    kubectl taint nodes --all node-role.kubernetes.io/control-plane:NoSchedule- 2>/dev/null || true
  fi

  if [[ "${INSTALL_CALICO}" == true ]]; then
    log_info "8. Installing Calico CNI (${CALICO_VERSION})..."
    kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml
    log_info "Waiting for calico-node DaemonSet rollout..."
    kubectl rollout status daemonset/calico-node -n kube-system --timeout=5m
    log_info "Waiting for calico-kube-controllers Deployment rollout..."
    kubectl rollout status deployment/calico-kube-controllers -n kube-system --timeout=5m
    log_info "Calico CNI is ready!"
  fi

  echo -e "\n=========================================="
  log_info "Control-plane initialized successfully!"
  kubectl get nodes -o wide
  echo -e "\nWorker join command:"
  kubeadm token create --print-join-command
  echo "=========================================="

elif [[ "${ROLE}" == "worker" ]]; then
  if [[ -f "/etc/kubernetes/kubelet.conf" ]]; then
    log_warn "Worker node is already joined to a cluster (/etc/kubernetes/kubelet.conf exists). Skipping join."
  elif [[ -n "${JOIN_CMD}" ]]; then
    log_info "6. Joining worker node to cluster..."
    eval "${JOIN_CMD}"
    log_info "Worker successfully joined the cluster!"
  else
    echo -e "\n=========================================="
    log_info "Worker node prerequisites configured successfully!"
    log_info "Ready for manual or Ansible 'kubeadm join' execution."
    echo "=========================================="
  fi
fi
