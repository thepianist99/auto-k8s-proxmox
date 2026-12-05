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

delete_vm() {
  local vmid="$1"
  local label="$2"

  local status_resp
  status_resp=$(pve_api GET "/nodes/${PVE_NODE}/qemu/${vmid}/status/current" || true)
  local status
  status=$(echo "${status_resp}" | jq -r '.data.status // empty')

  if [[ -z "${status}" ]]; then
    log_warn "VM ${vmid} (${label}) does not exist. Skipping."
    return 0
  fi

  if [[ "${status}" == "running" ]]; then
    log_info "Stopping VM ${vmid} (${label})..."
    local stop_resp stop_upid
    stop_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu/${vmid}/status/stop")
    stop_upid=$(echo "${stop_resp}" | jq -r '.data // empty')
    if [[ -n "${stop_upid}" && "${stop_upid}" != "null" ]]; then
      pve_wait_task "${stop_upid}"
    fi
  fi

  log_info "Deleting VM ${vmid} (${label})..."
  local del_resp del_upid
  del_resp=$(pve_api DELETE "/nodes/${PVE_NODE}/qemu/${vmid}?purge=1&destroy-unreferenced-disks=1")
  del_upid=$(echo "${del_resp}" | jq -r '.data // empty')
  if [[ -n "${del_upid}" && "${del_upid}" != "null" ]]; then
    pve_wait_task "${del_upid}"
  fi
  log_ok "Deleted VM ${vmid} (${label})."
}

for worker in "${WORKER_NODES[@]}"; do
  parse_node_spec "${worker}"
  delete_vm "${NODE_VMID}" "${NODE_HOSTNAME}"
done

parse_node_spec "${MASTER_NODE}"
delete_vm "${NODE_VMID}" "${NODE_HOSTNAME}"

if [[ "${WITH_TEMPLATE}" == "true" ]]; then
  delete_vm "${TEMPLATE_VMID}" "${TEMPLATE_NAME}"
fi

log_ok "Teardown complete."
