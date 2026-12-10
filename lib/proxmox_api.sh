#!/usr/bin/env bash
# ==============================================================================
# Proxmox VE REST API Helper Library
# ==============================================================================

set -euo pipefail

PVE_TICKET=""
PVE_CSRF_TOKEN=""

# Compatibility: config.env files written before MASTER_NODES set a single MASTER_NODE.
if ! declare -p MASTER_NODES &>/dev/null && [[ -n "${MASTER_NODE:-}" ]]; then
  MASTER_NODES=("${MASTER_NODE}")
fi

log_info()  { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
log_ok()    { echo -e "\033[1;32m[OK]\033[0m    $*"; }
log_warn()  { echo -e "\033[1;33m[WARN]\033[0m  $*"; }
log_error() { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; }

pve_curl_opts() {
  if [[ "${PVE_TLS_VERIFY:-false}" == "true" ]]; then
    echo "-sS"
  else
    echo "-sSk"
  fi
}

pve_login() {
  local base_url="https://${PVE_HOST}:${PVE_PORT}/api2/json"
  local curl_opts
  curl_opts=$(pve_curl_opts)

  log_info "Authenticating to Proxmox VE API at ${PVE_HOST}:${PVE_PORT} as ${PVE_USER}..."
  local resp
  resp=$(curl ${curl_opts} -X POST "${base_url}/access/ticket" \
    --data-urlencode "username=${PVE_USER}" \
    --data-urlencode "password=${PVE_PASSWORD}")

  PVE_TICKET=$(echo "${resp}" | jq -r '.data.ticket // empty')
  PVE_CSRF_TOKEN=$(echo "${resp}" | jq -r '.data.CSRFPreventionToken // empty')

  if [[ -z "${PVE_TICKET}" || -z "${PVE_CSRF_TOKEN}" ]]; then
    log_error "Failed to authenticate to Proxmox VE API. Response: ${resp}"
    exit 1
  fi
  log_ok "Authenticated to Proxmox VE API."
}

pve_api() {
  local method="$1"
  local endpoint="$2"
  shift 2
  local base_url="https://${PVE_HOST}:${PVE_PORT}/api2/json"
  local curl_opts
  curl_opts=$(pve_curl_opts)

  local extra_headers=()
  if [[ "${method}" != "GET" ]]; then
    extra_headers+=(-H "CSRFPreventionToken: ${PVE_CSRF_TOKEN}")
  fi

  curl ${curl_opts} -X "${method}" "${base_url}${endpoint}" \
    -b "PVEAuthCookie=${PVE_TICKET}" \
    "${extra_headers[@]}" \
    "$@"
}

pve_wait_task() {
  local upid="$1"
  local encoded_upid
  encoded_upid=$(printf '%s' "${upid}" | jq -sRr @uri)
  local status="running"

  log_info "Waiting for Proxmox task ${upid}..."
  while [[ "${status}" == "running" ]]; do
    sleep 2
    local resp
    resp=$(pve_api GET "/nodes/${PVE_NODE}/tasks/${encoded_upid}/status")
    status=$(echo "${resp}" | jq -r '.data.status // "unknown"')
    if [[ "${status}" == "stopped" ]]; then
      local exitstatus
      exitstatus=$(echo "${resp}" | jq -r '.data.exitstatus // "unknown"')
      if [[ "${exitstatus}" == "OK" ]]; then
        log_ok "Task completed successfully."
        return 0
      else
        log_error "Task failed with exitstatus: ${exitstatus}"
        return 1
      fi
    fi
  done
}

# Parse node spec "VMID:HOSTNAME:IP:CORES:MEMORY_MB:DISK_GB"
parse_node_spec() {
  local spec="$1"
  IFS=':' read -r NODE_VMID NODE_HOSTNAME NODE_IP NODE_CORES NODE_MEM NODE_DISK <<< "${spec}"
}

# Stop (if running) and delete a VM with its disks. Missing VMs are skipped.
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
