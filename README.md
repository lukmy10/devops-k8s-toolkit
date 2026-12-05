# 🛠️ DevOps Kubernetes Toolkit (`devops-k8s-toolkit`)

[![Lint Scripts & Manifests](https://github.com/lukmy10/devops-k8s-toolkit/actions/workflows/lint.yml/badge.svg)](https://github.com/lukmy10/devops-k8s-toolkit/actions/workflows/lint.yml)

A modular, idempotent, and **non-interactive** CLI toolkit for provisioning, hardening, and extending Kubernetes clusters on Ubuntu/Debian systems.

---

## 📦 Toolkit Modules

| Module | Entrypoint | Description |
| :--- | :--- | :--- |
| **1. `k8s-bootstrapper`** | `k8s-bootstrapper/k8s-bootstrapper.sh` | Bootstraps Control Plane & Worker nodes (`containerd`, `kubeadm`, `kubelet`, `kubectl`), installs Calico CNI/Helm, and supports `--reset`. |
| **2. `k8s-node-hardener`** | `k8s-node-hardener/node-hardener.sh` | Applies OS & K8s security hardening: role-aware UFW firewall, SSH hardening, Fail2ban, sysctl, and unattended upgrades. |
| **3. `rook-ceph-storage-kit`** | `rook-ceph-storage-kit/ceph-storage-kit.sh` | Loads `rbd` kernel modules, deploys Rook-Ceph operator/cluster, and configures CephFS (`RWX`) and Ceph RBD (`RWO`) storage classes. |
| **4. `jenkins-ci-kit`** | `jenkins-ci-kit/jenkins-kit.sh` | Deploys Jenkins via Helm with persistent storage & RBAC, managing pipeline jobs programmatically via the Jenkins REST API. |
| **5. `argocd-gitops-kit`** | `argocd-gitops-kit/argocd-kit.sh` | Installs Argo CD (server-side apply), exposes the UI (`NodePort`/`LoadBalancer`), installs CLI, and retrieves credentials. |

---

## 🚀 Quick Start & Recommended Execution Order

### Step 0: Clone & Set Permissions
```bash
git clone https://github.com/lukmy10/devops-k8s-toolkit.git
cd devops-k8s-toolkit
find . -type f -name "*.sh" -exec chmod +x {} +
```

### Step 1: Bootstrap Kubernetes Cluster (`k8s-bootstrapper`)
* **Control Plane (add `--untaint-control-plane` for 1- or 2-node clusters):**
  ```bash
  sudo ./k8s-bootstrapper/k8s-bootstrapper.sh --role control-plane --k8s-version v1.35 --install-calico --install-helm --untaint-control-plane
  ```
* **Worker node:**
  ```bash
  sudo ./k8s-bootstrapper/k8s-bootstrapper.sh --role worker --k8s-version v1.35 --join-cmd "kubeadm join <IP>:6443 --token <TOKEN> --discovery-token-ca-cert-hash sha256:<HASH>"
  ```
* **Reset node:** `sudo ./k8s-bootstrapper/k8s-bootstrapper.sh --reset`

### Step 2: Harden Nodes (`k8s-node-hardener`)
```bash
sudo ./k8s-node-hardener/node-hardener.sh
# With custom VPC CIDR and SSH hardening:
sudo ./k8s-node-hardener/node-hardener.sh --cluster-cidr 10.0.0.0/16 --disable-password-auth
```

### Step 3: Deploy Distributed Storage (`rook-ceph-storage-kit`)
* **Prepare all nodes (Control Plane & Workers — loads `rbd` kernel module on every node scheduling pods):**
  ```bash
  sudo ./rook-ceph-storage-kit/ceph-storage-kit.sh --action prep-node
  ```
* **Install Rook-Ceph & configure storage (run once from Control Plane / admin host):**
  ```bash
  ./rook-ceph-storage-kit/ceph-storage-kit.sh --action install --mode rwx
  ./rook-ceph-storage-kit/ceph-storage-kit.sh --action status
  ```


### Step 4: Deploy Jenkins CI & Seed Pipelines (`jenkins-ci-kit`)
```bash
./jenkins-ci-kit/jenkins-kit.sh --action all --mode rwx
./jenkins-ci-kit/jenkins-kit.sh --action seed-job --job-name CUSTOM-PIPELINE --job-xml ./path/to/job.xml
./jenkins-ci-kit/jenkins-kit.sh --action credentials
```

### Step 5: Deploy Argo CD (`argocd-gitops-kit`)
```bash
./argocd-gitops-kit/argocd-kit.sh --action install
sudo ./argocd-gitops-kit/argocd-kit.sh --action install-cli
./argocd-gitops-kit/argocd-kit.sh --action credentials
```

---

## 🧩 Design Principles & Prerequisites

* **Design Principles:** Non-Interactive by design (CLI flags, zero `read` prompts), idempotent execution, self-contained scripts, and granular control (`--help`).
* **Prerequisites:** Ubuntu 22.04/24.04 LTS or Debian 12; `sudo`/root privileges; basic CLI tools (`curl`, `gpg`, `jq`, `git`, `kubectl`, `helm`).

---

## 🔗 Related Projects (Full-Stack IaC Edition)

Looking for **one-click cloud provisioning** (AWS & DigitalOcean) that orchestrates this entire stack automatically using **Terraform** and **Ansible**?

* 👉 **[nextgen-v2-devops-platform-argocd-gitops-cephfs](https://github.com/lukmy10/nextgen-v2-devops-platform-argocd-gitops-cephfs)** — End-to-end multi-cloud platform featuring 2-cycle dynamic Terraform firewalling (AWS Security Groups), Ansible orchestration, Rook-Ceph (`RWX`/`RWO`), Jenkins CI, and Argo CD GitOps.

---

## 📄 License

This project is open-source and available under the terms of the [Apache License 2.0](LICENSE).