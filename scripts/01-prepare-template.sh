#!/usr/bin/env bash
# ==============================================================================
# 01-prepare-template.sh
# Downloads Ubuntu Cloud Image to Proxmox & creates a Cloud-Init VM template
# ==============================================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

pve_login

# Sync Proxmox host timezone & NTP
if [[ -n "${TIMEZONE:-}" ]]; then
  log_info "Setting Proxmox host (${PVE_NODE}) timezone to ${TIMEZONE} and restarting NTP..."
  pve_api PUT "/nodes/${PVE_NODE}/time" --data-urlencode "timezone=${TIMEZONE}" >/dev/null || true
  pve_api POST "/nodes/${PVE_NODE}/services/chrony/restart" >/dev/null || true
fi

# Check if template already exists
log_info "Checking if template VMID ${TEMPLATE_VMID} already exists on ${PVE_NODE}..."
existing=$(pve_api GET "/nodes/${PVE_NODE}/qemu/${TEMPLATE_VMID}/status/current" | jq -r '.data.vmid // empty')
if [[ -n "${existing}" ]]; then
  log_warn "Template VMID ${TEMPLATE_VMID} already exists. Skipping template creation."
  exit 0
fi

# 1. Download Ubuntu Cloud Image to Proxmox import storage (if not already present)
existing_img=$(pve_api GET "/nodes/${PVE_NODE}/storage/${PVE_IMPORT_STORAGE}/content?content=import" \
  | jq -r --arg vol "${PVE_IMPORT_STORAGE}:import/${UBUNTU_IMAGE_FILENAME}" '.data[]? | select(.volid == $vol) | .volid // empty')

if [[ -n "${existing_img}" ]]; then
  log_warn "${UBUNTU_IMAGE_FILENAME} already exists in ${PVE_IMPORT_STORAGE} on ${PVE_NODE}. Skipping download."
else
  log_info "Downloading ${UBUNTU_IMAGE_FILENAME} to ${PVE_IMPORT_STORAGE} on ${PVE_NODE}..."
  dl_resp=$(pve_api POST "/nodes/${PVE_NODE}/storage/${PVE_IMPORT_STORAGE}/download-url" \
    --data-urlencode "content=import" \
    --data-urlencode "filename=${UBUNTU_IMAGE_FILENAME}" \
    --data-urlencode "url=${UBUNTU_IMAGE_URL}")

  dl_upid=$(echo "${dl_resp}" | jq -r '.data // empty')
  if [[ -z "${dl_upid}" ]]; then
    log_error "Failed to initiate image download: ${dl_resp}"
    exit 1
  fi
  pve_wait_task "${dl_upid}"
fi

# 2. Create VM and import cloud image disk
vlan_opt=""
if [[ -n "${PVE_VLAN:-}" ]]; then
  vlan_opt=",tag=${PVE_VLAN}"
fi

log_info "Creating template VM ${TEMPLATE_VMID} (${TEMPLATE_NAME})..."
create_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu" \
  --data-urlencode "vmid=${TEMPLATE_VMID}" \
  --data-urlencode "name=${TEMPLATE_NAME}" \
  --data-urlencode "ostype=l26" \
  --data-urlencode "cpu=host" \
  --data-urlencode "cores=2" \
  --data-urlencode "memory=2048" \
  --data-urlencode "scsihw=virtio-scsi-single" \
  --data-urlencode "scsi0=${PVE_STORAGE}:0,import-from=${PVE_IMPORT_STORAGE}:import/${UBUNTU_IMAGE_FILENAME}" \
  --data-urlencode "ide2=${PVE_STORAGE}:cloudinit" \
  --data-urlencode "boot=order=scsi0" \
  --data-urlencode "serial0=socket" \
  --data-urlencode "vga=serial0" \
  --data-urlencode "agent=enabled=1" \
  --data-urlencode "net0=virtio,bridge=${PVE_BRIDGE}${vlan_opt}")

create_upid=$(echo "${create_resp}" | jq -r '.data // empty')
if [[ -z "${create_upid}" ]]; then
  log_error "Failed to create template VM: ${create_resp}"
  exit 1
fi
pve_wait_task "${create_upid}"

# 3. Convert VM to template
log_info "Converting VM ${TEMPLATE_VMID} to a Proxmox template..."
tmpl_resp=$(pve_api POST "/nodes/${PVE_NODE}/qemu/${TEMPLATE_VMID}/template")
tmpl_upid=$(echo "${tmpl_resp}" | jq -r '.data // empty')
if [[ -n "${tmpl_upid}" && "${tmpl_upid}" != "null" ]]; then
  pve_wait_task "${tmpl_upid}"
fi

log_ok "Ubuntu ${UBUNTU_RELEASE} Cloud-Init template (${TEMPLATE_VMID}) is ready."
