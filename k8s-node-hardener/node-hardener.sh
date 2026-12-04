#!/usr/bin/env bash
# ==============================================================================
# node-hardener.sh
# Universal, idempotent OS & Kubernetes node security hardening tool
# Configures UFW (K8s, Calico BGP/VXLAN/IPIP, Ceph), SSH, Fail2ban & sysctl.
# ==============================================================================

set -euo pipefail

# --- Default Configuration ---
ROLE="auto"
SSH_PORT="22"
CLUSTER_CIDR=""
DISABLE_PASSWORD_AUTH=false
ENABLE_CEPH_PORTS=true
ENABLE_NODEPORTS=true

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
Usage: sudo $0 [OPTIONS]

Options:
  --role <auto|control-plane|worker>  Node role (default: auto-detect via kube-apiserver.yaml)
  --ssh-port <port>                   SSH port to allow in UFW & Fail2ban (default: ${SSH_PORT})
  --cluster-cidr <cidr>               Restrict internal K8s/Calico/Ceph ports to private subnet (e.g., 10.0.0.0/16)
  --disable-password-auth             Set 'PasswordAuthentication no' in sshd config
  --no-ceph                           Do not open Rook-Ceph ports (6789, 3300, 6800-7300)
  --no-nodeport                       Do not open NodePort range (30000-32767)
  -h, --help                          Show this help message

Examples:
  # Auto-detect role and apply full K8s + Calico + Ceph hardening:
  sudo $0

  # Harden Control Plane before K8s install, restricting internal ports to VPC CIDR:
  sudo $0 --role control-plane --cluster-cidr 10.10.0.0/16 --disable-password-auth

  # Harden standalone K8s Worker without Ceph storage:
  sudo $0 --role worker --no-ceph
EOF
  exit 0
}

# --- Argument Parsing ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --role)                  ROLE="$2"; shift 2 ;;
    --ssh-port)              SSH_PORT="$2"; shift 2 ;;
    --cluster-cidr)          CLUSTER_CIDR="$2"; shift 2 ;;
    --disable-password-auth) DISABLE_PASSWORD_AUTH=true; shift ;;
    --no-ceph)               ENABLE_CEPH_PORTS=false; shift ;;
    --no-nodeport)           ENABLE_NODEPORTS=false; shift ;;
    -h|--help)               usage ;;
    *)                       log_error "Unknown option: $1"; usage ;;
  esac
done

# --- Root Check ---
if [[ "$(id -u)" -ne 0 ]]; then
  log_error "Execute this script with sudo or as root."
  exit 1
fi

# --- Role Detection / Validation ---
if [[ "${ROLE}" == "auto" ]]; then
  if [[ -f "/etc/kubernetes/manifests/kube-apiserver.yaml" ]]; then
    NODE_ROLE="control-plane"
  else
    NODE_ROLE="worker"
  fi
elif [[ "${ROLE}" == "control-plane" || "${ROLE}" == "worker" ]]; then
  NODE_ROLE="${ROLE}"
else
  log_error "Invalid --role '${ROLE}'. Must be 'auto', 'control-plane', or 'worker'."
  exit 1
fi

echo "========================================================================"
echo "SYSTEM & KUBERNETES NODE SECURITY HARDENING (ROLE: ${NODE_ROLE^^})"
echo "========================================================================"

# ==============================================================================
# 1. INSTALL SECURITY TOOLS
# ==============================================================================
log_info "1. Installing security packages (ufw, fail2ban, unattended-upgrades)..."
while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1; do
  log_warn "Waiting for apt/dpkg locks to be released..."
  sleep 2
done

apt-get -o DPkg::Lock::Timeout=300 update -qq
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq \
  ufw fail2ban unattended-upgrades

# ==============================================================================
# 2. CONFIGURE FIREWALL (UFW)
# ==============================================================================
log_info "2. Configuring UFW firewall for role: ${NODE_ROLE^^}..."
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null

# Helper to scope internal rules to CLUSTER_CIDR if provided
allow_internal() {
  local port_proto="$1"
  local comment="$2"
  if [[ -n "${CLUSTER_CIDR}" ]]; then
    ufw allow from "${CLUSTER_CIDR}" to any port "${port_proto%/*}" proto "${port_proto#*/}" comment "${comment}" >/dev/null
  else
    ufw allow "${port_proto}" comment "${comment}" >/dev/null
  fi
}

# Public / Management access
ufw allow "${SSH_PORT}/tcp" comment 'SSH Access' >/dev/null

if [[ "${ENABLE_NODEPORTS}" == true ]]; then
  ufw allow 30000:32767/tcp comment 'Kubernetes NodePort Services' >/dev/null
fi

# Internal Kubernetes & Calico CNI rules
allow_internal "10250/tcp" "Kubelet API"
allow_internal "179/tcp"   "Calico BGP"
allow_internal "4789/udp"  "Calico VXLAN"

# Calico IP-in-IP (protocol 4) in /etc/ufw/before.rules
if ! grep -q -- "-A ufw-before-input -p 4 -j ACCEPT" /etc/ufw/before.rules; then
  sed -i '/^COMMIT/i # Allow Calico IP-in-IP (protocol 4)\n-A ufw-before-input -p 4 -j ACCEPT\n-A ufw-before-output -p 4 -j ACCEPT\n' /etc/ufw/before.rules
  log_info "Added Calico IP-in-IP (protocol 4) rule to /etc/ufw/before.rules"
fi

# Rook-Ceph Storage rules
if [[ "${ENABLE_CEPH_PORTS}" == true ]]; then
  allow_internal "6789/tcp"      "Ceph Monitor v1"
  allow_internal "3300/tcp"      "Ceph Monitor v2"
  allow_internal "6800:7300/tcp" "Ceph OSD & Daemons"
fi

# Control Plane specific rules
if [[ "${NODE_ROLE}" == "control-plane" ]]; then
  log_info "Applying additional Control Plane firewall rules..."
  ufw allow 6443/tcp comment 'Kubernetes API Server' >/dev/null
  allow_internal "2379:2380/tcp" "etcd server client API"
  allow_internal "10259/tcp"     "kube-scheduler"
  allow_internal "10257/tcp"     "kube-controller-manager"
fi

ufw --force enable >/dev/null
ufw reload >/dev/null
ufw status numbered

# ==============================================================================
# 3. HARDEN SSH CONFIGURATION
# ==============================================================================
log_info "3. Hardening SSH daemon configuration..."
SSHD_HARDENING_CONF="/etc/ssh/sshd_config.d/99-k8s-hardening.conf"
mkdir -p /etc/ssh/sshd_config.d

cat <<EOF > "${SSHD_HARDENING_CONF}"
Port ${SSH_PORT}
PermitEmptyPasswords no
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
KbdInteractiveAuthentication no
KerberosAuthentication no
GSSAPIAuthentication no
ClientAliveInterval 300
ClientAliveCountMax 2
EOF

if [[ "${DISABLE_PASSWORD_AUTH}" == true ]]; then
  echo "PasswordAuthentication no" >> "${SSHD_HARDENING_CONF}"
fi

if sshd -t; then
  systemctl reload ssh 2>/dev/null || systemctl reload sshd
  log_info "SSH configuration hardened and reloaded."
else
  log_error "SSH config syntax check failed. Reverting..."
  rm -f "${SSHD_HARDENING_CONF}"
  exit 1
fi

# ==============================================================================
# 4. CONFIGURE FAIL2BAN
# ==============================================================================
log_info "4. Configuring Fail2ban for SSH brute-force protection..."
cat <<EOF > /etc/fail2ban/jail.local
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
backend = systemd

[sshd]
enabled = true
port = ${SSH_PORT}
logpath = %(sshd_log)s
EOF

systemctl enable fail2ban >/dev/null
systemctl restart fail2ban
systemctl is-active --quiet fail2ban && log_info "Fail2ban is active."

# ==============================================================================
# 5. KERNEL NETWORK SECURITY (SYSCTL)
# ==============================================================================
log_info "5. Applying Kubernetes-compatible kernel sysctl hardening..."
cat <<EOF > /etc/sysctl.d/99-k8s-security.conf
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
EOF

sysctl --system >/dev/null
log_info "Kernel network hardening parameters applied."

# ==============================================================================
# 6. AUTOMATIC SECURITY UPDATES
# ==============================================================================
log_info "6. Enabling unattended security upgrades..."
systemctl enable unattended-upgrades.service >/dev/null
systemctl start unattended-upgrades.service
dpkg-reconfigure -f noninteractive unattended-upgrades

echo -e "\n========================================================================"
log_info "Security hardening for ${NODE_ROLE^^} completed successfully!"
echo "========================================================================"

