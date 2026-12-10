#!/usr/bin/env bash
# ==============================================================================
# 03-install-k8s-prereqs.sh
# Configures OS prerequisites, installs CRI-O, and installs kubeadm/kubelet/kubectl
# on the given node specs (default: all masters + all workers).
# ==============================================================================

set -euo pipefail
trap 'echo "[REMOTE ERROR] Failed at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

if [[ $# -gt 0 ]]; then
  NODES=("$@")
else
  NODES=("${MASTER_NODES[@]}" "${WORKER_NODES[@]}")
fi

install_node_prereqs() {
  local spec="$1"
  parse_node_spec "${spec}"

  log_info "Installing CRI-O ${CRIO_VERSION} and Kubernetes ${K8S_VERSION} on ${NODE_HOSTNAME} (${NODE_IP})..."

  ssh -o StrictHostKeyChecking=no "${VM_USER}@${NODE_IP}" \
    "K8S_VERSION='${K8S_VERSION}' K8S_MINOR='${K8S_MINOR}' CRIO_VERSION='${CRIO_VERSION}' TIMEZONE='${TIMEZONE:-}' bash -s" <<'EOF'
set -euo pipefail
trap 'echo "[REMOTE ERROR] Failed at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_SUSPEND=1

# 0. Sync timezone & NTP
sudo timedatectl set-timezone "${TIMEZONE:-Asia/Kolkata}"
sudo timedatectl set-ntp true
sudo systemctl restart systemd-timesyncd 2>/dev/null || true

# 1. Disable swap
sudo swapoff -a
sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab

# 2. Kernel modules & sysctl
cat <<MOD | sudo tee /etc/modules-load.d/k8s.conf >/dev/null
overlay
br_netfilter
MOD
sudo modprobe overlay
sudo modprobe br_netfilter

cat <<SYSCTL | sudo tee /etc/sysctl.d/k8s.conf >/dev/null
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
SYSCTL
sudo sysctl --system >/dev/null

# 3. Base packages
APT_LOCK_OPT="-o DPkg::Lock::Timeout=120"
sudo apt-get ${APT_LOCK_OPT} update -qq
sudo apt-get ${APT_LOCK_OPT} install -y -qq apt-transport-https ca-certificates curl gpg software-properties-common

sudo mkdir -p -m 755 /etc/apt/keyrings

# 4. Install CRI-O (use CRIO_VERSION if available, otherwise fall back to latest stable)
RESOLVED_CRIO_VERSION=""
for ver in "${CRIO_VERSION}" 1.37 1.36 1.35 1.34 1.33 1.32; do
  if curl -fsSLI "https://pkgs.k8s.io/addons:/cri-o:/stable:/v${ver}/deb/Release.key" >/dev/null 2>&1; then
    RESOLVED_CRIO_VERSION="${ver}"
    break
  fi
done
if [[ -z "${RESOLVED_CRIO_VERSION}" ]]; then
  echo "ERROR: Could not find a valid CRI-O stable repository on pkgs.k8s.io." >&2
  exit 1
fi
echo "Using CRI-O v${RESOLVED_CRIO_VERSION}..."
curl -fsSL "https://pkgs.k8s.io/addons:/cri-o:/stable:/v${RESOLVED_CRIO_VERSION}/deb/Release.key" | \
  sudo gpg --dearmor --yes -o /etc/apt/keyrings/cri-o-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/cri-o-apt-keyring.gpg] https://pkgs.k8s.io/addons:/cri-o:/stable:/v${RESOLVED_CRIO_VERSION}/deb/ /" | \
  sudo tee /etc/apt/sources.list.d/cri-o.list >/dev/null

# 5. Install Kubernetes packages
curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/Release.key" | \
  sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/ /" | \
  sudo tee /etc/apt/sources.list.d/kubernetes.list >/dev/null

sudo apt-get ${APT_LOCK_OPT} update -qq
sudo apt-get ${APT_LOCK_OPT} install -y -qq cri-o

sudo systemctl daemon-reload
sudo systemctl enable --now crio

K8S_PKG_VER=$(apt-cache madison kubeadm | awk -v ver="${K8S_VERSION}" '$3 ~ "^"ver"-" && !found {print $3; found=1}')
if [[ -z "${K8S_PKG_VER}" ]]; then
  echo "ERROR: Kubernetes package version ${K8S_VERSION} not found in apt repo." >&2
  exit 1
fi

sudo apt-get ${APT_LOCK_OPT} install -y -qq \
  "kubelet=${K8S_PKG_VER}" \
  "kubeadm=${K8S_PKG_VER}" \
  "kubectl=${K8S_PKG_VER}"

sudo apt-mark hold kubelet kubeadm kubectl cri-o
sudo systemctl enable kubelet
EOF

  log_ok "Prerequisites installed on ${NODE_HOSTNAME} (${NODE_IP})."
}

for node in "${NODES[@]}"; do
  install_node_prereqs "${node}"
done

log_ok "All nodes are configured with CRI-O ${CRIO_VERSION} and Kubernetes ${K8S_VERSION}."
