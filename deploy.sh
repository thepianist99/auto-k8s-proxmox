#!/usr/bin/env bash
# ==============================================================================
# deploy.sh
# End-to-end Kubernetes 1.37.2 cluster provisioning on Proxmox VE
# ==============================================================================

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

for cmd in curl jq ssh scp helm kubectl; do
  if ! command -v "${cmd}" &>/dev/null; then
    log_error "Required command '${cmd}' not found on Jump VM. Please install it first."
    exit 1
  fi
done

if [[ ${#MASTER_NODES[@]} -gt 1 && -z "${CONTROL_PLANE_VIP:-}" ]]; then
  log_error "MASTER_NODES lists ${#MASTER_NODES[@]} control planes but CONTROL_PLANE_VIP is empty. Set a free IP for the API virtual IP in config.env."
  exit 1
fi

log_info "Starting Kubernetes ${K8S_VERSION} cluster deployment on Proxmox (${PVE_NODE})..."

bash "${ROOT_DIR}/scripts/01-prepare-template.sh"
bash "${ROOT_DIR}/scripts/02-provision-vms.sh"
bash "${ROOT_DIR}/scripts/03-install-k8s-prereqs.sh"
bash "${ROOT_DIR}/scripts/04-init-cluster.sh"
bash "${ROOT_DIR}/scripts/05-install-addons.sh"

log_ok "=================================================================="
log_ok " Kubernetes ${K8S_VERSION} cluster is up and running!"
log_ok " Run 'kubectl get nodes' to verify."
log_ok "=================================================================="
