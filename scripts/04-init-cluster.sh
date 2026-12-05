#!/usr/bin/env bash
# ==============================================================================
# 04-init-cluster.sh
# Initializes Kubernetes control plane on Master (with kube-proxy & taint),
# joins Worker nodes, and fetches kubeconfig to the Jump VM.
# ==============================================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

parse_node_spec "${MASTER_NODE}"
MASTER_IP="${NODE_IP}"
MASTER_HOST="${NODE_HOSTNAME}"

log_info "Initializing Kubernetes ${K8S_VERSION} control plane on ${MASTER_HOST} (${MASTER_IP})..."

ssh -o StrictHostKeyChecking=no "${VM_USER}@${MASTER_IP}" \
  "K8S_VERSION='${K8S_VERSION}' POD_CIDR='${POD_CIDR}' SERVICE_CIDR='${SERVICE_CIDR}' MASTER_IP='${MASTER_IP}' bash -s" <<'EOF'
set -euo pipefail

if [[ -f /etc/kubernetes/admin.conf ]]; then
  echo "Control plane already initialized. Skipping kubeadm init."
  exit 0
fi

sudo kubeadm init \
  --kubernetes-version="v${K8S_VERSION}" \
  --cri-socket="unix:///var/run/crio/crio.sock" \
  --pod-network-cidr="${POD_CIDR}" \
  --service-cidr="${SERVICE_CIDR}" \
  --apiserver-advertise-address="${MASTER_IP}"

mkdir -p "${HOME}/.kube"
sudo cp -f /etc/kubernetes/admin.conf "${HOME}/.kube/config"
sudo chown "$(id -u):$(id -g)" "${HOME}/.kube/config"
EOF

log_info "Copying kubeconfig to Jump VM (${HOME}/.kube/config)..."
mkdir -p "${HOME}/.kube"
scp -o StrictHostKeyChecking=no "${VM_USER}@${MASTER_IP}:~/.kube/config" "${HOME}/.kube/config"
chmod 600 "${HOME}/.kube/config"

log_info "Generating kubeadm join command..."
JOIN_CMD=$(ssh -o StrictHostKeyChecking=no "${VM_USER}@${MASTER_IP}" "sudo kubeadm token create --print-join-command")

for worker in "${WORKER_NODES[@]}"; do
  parse_node_spec "${worker}"
  log_info "Joining worker ${NODE_HOSTNAME} (${NODE_IP}) to the cluster..."
  ssh -o StrictHostKeyChecking=no "${VM_USER}@${NODE_IP}" "bash -s" <<EOF
set -euo pipefail
if [[ -f /etc/kubernetes/kubelet.conf ]]; then
  echo "Worker ${NODE_HOSTNAME} already joined. Skipping."
  exit 0
fi
sudo ${JOIN_CMD} --cri-socket="unix:///var/run/crio/crio.sock"
EOF
  log_ok "Worker ${NODE_HOSTNAME} joined."
done

log_ok "Kubernetes cluster initialized. Master remains tainted (NoSchedule)."
