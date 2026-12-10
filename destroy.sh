#!/usr/bin/env bash
# ==============================================================================
# destroy.sh
# Stops and deletes the Kubernetes VMs from Proxmox VE via API.
# Pass --with-template to also delete the Ubuntu Cloud-Init template.
# ==============================================================================

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

WITH_TEMPLATE=false
if [[ "${1:-}" == "--with-template" ]]; then
  WITH_TEMPLATE=true
fi

pve_login

for worker in "${WORKER_NODES[@]}"; do
  parse_node_spec "${worker}"
  delete_vm "${NODE_VMID}" "${NODE_HOSTNAME}"
done

for master in "${MASTER_NODES[@]}"; do
  parse_node_spec "${master}"
  delete_vm "${NODE_VMID}" "${NODE_HOSTNAME}"
done

if [[ "${WITH_TEMPLATE}" == "true" ]]; then
  delete_vm "${TEMPLATE_VMID}" "${TEMPLATE_NAME}"
fi

log_ok "Teardown complete."
