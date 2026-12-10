#!/usr/bin/env bash
# ==============================================================================
# 02-provision-vms.sh
# Clones the Ubuntu template for the given node specs (default: all masters + all
# workers), configures Cloud-Init, resizes disks, and boots the VMs via the
# Proxmox VE API. With NO_RECREATE=1 an existing VMID is an error, not deleted.
# ==============================================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

if [[ $# -gt 0 ]]; then
  NODES=("$@")
else
  NODES=("${MASTER_NODES[@]}" "${WORKER_NODES[@]}")
fi

if [[ ! -f "${VM_SSH_PUBKEY_PATH}" ]]; then
  log_error "SSH public key not found at ${VM_SSH_PUBKEY_PATH}. Generate one with 'ssh-keygen -t rsa -b 4096' or update VM_SSH_PUBKEY_PATH in config.env."
  exit 1
fi
SSH_PUBKEY=$(cat "${VM_SSH_PUBKEY_PATH}")
# Proxmox VE API requires sshkeys to be URI-encoded inside the parameter value
ENCODED_SSH_PUBKEY=$(printf '%s' "${SSH_PUBKEY}" | jq -sRr @uri)

pve_login

provision_vm() {
  local spec="$1"
  parse_node_spec "${spec}"

  local existing
  existing=$(pve_api GET "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/status/current" | jq -r '.data.vmid // empty')
  if [[ -n "${existing}" && "${NO_RECREATE:-}" == "1" ]]; then
    log_error "VM ${NODE_VMID} already exists; refusing to delete it for new node ${NODE_HOSTNAME}."
    exit 1
  fi
  if [[ -n "${existing}" ]]; then
    log_warn "VM ${NODE_VMID} (${NODE_HOSTNAME}) already exists. Deleting and recreating..."
    local cur_status
    cur_status=$(pve_api GET "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/status/current" | jq -r '.data.status // "stopped"')
    if [[ "${cur_status}" == "running" ]]; then
      log_info "Stopping existing VM ${NODE_VMID} (${NODE_HOSTNAME})..."
      local stop_resp stop_upid
      stop_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/status/stop")
      stop_upid=$(echo "${stop_resp}" | jq -r '.data // empty')
      if [[ -n "${stop_upid}" && "${stop_upid}" != "null" ]]; then
        pve_wait_task "${stop_upid}"
      fi
    fi
    log_info "Deleting existing VM ${NODE_VMID} (${NODE_HOSTNAME})..."
    local del_resp del_upid
    del_resp=$(pve_api DELETE "/nodes/${PVE_NODE}/qemu/${NODE_VMID}?purge=1&destroy-unreferenced-disks=1")
    del_upid=$(echo "${del_resp}" | jq -r '.data // empty')
    if [[ -n "${del_upid}" && "${del_upid}" != "null" ]]; then
      pve_wait_task "${del_upid}"
    fi
    ssh-keygen -R "${NODE_IP}" >/dev/null 2>&1 || true
    ssh-keygen -R "${NODE_HOSTNAME}" >/dev/null 2>&1 || true
  fi

  log_info "Cloning template ${TEMPLATE_VMID} -> VM ${NODE_VMID} (${NODE_HOSTNAME})..."
  local clone_resp clone_upid
  clone_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu/${TEMPLATE_VMID}/clone" \
    --data-urlencode "newid=${NODE_VMID}" \
    --data-urlencode "name=${NODE_HOSTNAME}" \
    --data-urlencode "full=1" \
    --data-urlencode "storage=${PVE_STORAGE}")
  clone_upid=$(echo "${clone_resp}" | jq -r '.data // empty')
  if [[ -z "${clone_upid}" ]]; then
    log_error "Failed to clone VM ${NODE_VMID}: ${clone_resp}"
    exit 1
  fi
  pve_wait_task "${clone_upid}"

  log_info "Configuring resources & Cloud-Init for ${NODE_HOSTNAME} (${NODE_IP})..."
  local cfg_resp cfg_upid
  cfg_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/config" \
    --data-urlencode "cores=${NODE_CORES}" \
    --data-urlencode "memory=${NODE_MEM}" \
    --data-urlencode "ciuser=${VM_USER}" \
    --data-urlencode "sshkeys=${ENCODED_SSH_PUBKEY}" \
    --data-urlencode "ipconfig0=ip=${NODE_IP}/${NETMASK_CIDR},gw=${GATEWAY}" \
    --data-urlencode "nameserver=${DNS_SERVERS}")
  if echo "${cfg_resp}" | jq -e '.errors' >/dev/null 2>&1; then
    log_error "Failed to configure VM ${NODE_VMID} (${NODE_HOSTNAME}): ${cfg_resp}"
    exit 1
  fi
  cfg_upid=$(echo "${cfg_resp}" | jq -r '.data // empty')
  if [[ -n "${cfg_upid}" && "${cfg_upid}" != "null" ]]; then
    pve_wait_task "${cfg_upid}"
  fi

  log_info "Resizing disk scsi0 to ${NODE_DISK}G for ${NODE_HOSTNAME}..."
  pve_api PUT "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/resize" \
    --data-urlencode "disk=scsi0" \
    --data-urlencode "size=${NODE_DISK}G" >/dev/null

  local vm_status
  vm_status=$(pve_api GET "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/status/current" | jq -r '.data.status // "stopped"')
  if [[ "${vm_status}" != "running" ]]; then
    log_info "Starting VM ${NODE_VMID} (${NODE_HOSTNAME})..."
    local start_resp start_upid
    start_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/status/start")
    start_upid=$(echo "${start_resp}" | jq -r '.data // empty')
    if [[ -n "${start_upid}" && "${start_upid}" != "null" ]]; then
      pve_wait_task "${start_upid}"
    fi
  else
    log_warn "VM ${NODE_VMID} (${NODE_HOSTNAME}) is already running."
  fi

  log_info "Waiting 20s for initial Cloud-Init before rebooting VM ${NODE_VMID} (${NODE_HOSTNAME})..."
  sleep 20
  log_info "Rebooting VM ${NODE_VMID} (${NODE_HOSTNAME})..."
  local reboot_resp reboot_upid
  reboot_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu/${NODE_VMID}/status/reboot")
  reboot_upid=$(echo "${reboot_resp}" | jq -r '.data // empty')
  if [[ -n "${reboot_upid}" && "${reboot_upid}" != "null" ]]; then
    pve_wait_task "${reboot_upid}"
  fi
}

for node in "${NODES[@]}"; do
  provision_vm "${node}"
done

# Wait for SSH on all nodes
wait_for_ssh() {
  local ip="$1"
  local host="$2"
  log_info "Waiting for SSH on ${host} (${ip})..."
  local max_retries=60
  local attempt=0
  local interval=5
  while ! ssh -o StrictHostKeyChecking=no -o ConnectTimeout=3 -o BatchMode=yes "${VM_USER}@${ip}" "true" 2>/dev/null; do
    attempt=$((attempt + 1))
    if [[ ${attempt} -ge ${max_retries} ]]; then
      log_error "Timed out waiting for SSH on ${host} (${ip}) after $((max_retries * interval))s."
      log_error "Check the VM console in Proxmox (${host}) to verify Cloud-Init networking (${ip}/${NETMASK_CIDR}, gw ${GATEWAY}) and SSH key injection."
      exit 1
    fi
    if [[ $((attempt % 3)) -eq 0 ]]; then
      log_info "Still waiting for SSH on ${host} (${ip})... (attempt ${attempt}/${max_retries}, $((attempt * interval))s elapsed)"
    fi
    sleep "${interval}"
  done
  log_ok "SSH is ready on ${host} (${ip})."
}

for node in "${NODES[@]}"; do
  parse_node_spec "${node}"
  wait_for_ssh "${NODE_IP}" "${NODE_HOSTNAME}"
done

log_ok "All ${#NODES[@]} Kubernetes VMs are provisioned and reachable via SSH."
