#!/usr/bin/env bash
# ==============================================================================
# scale.sh
# Brings the cluster's nodes in line with MASTER_NODES and WORKER_NODES in
# config.env: adds configured control planes and workers that are missing, and
# (with --prune) drains and removes nodes that are no longer configured, at
# most one control plane per run. Adding control planes needs a cluster built
# with CONTROL_PLANE_VIP.
# Usage: ./scale.sh [--prune] [--dry-run]
# ==============================================================================

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "Usage: $0 [--prune] [--dry-run]" >&2
  echo "Adds control planes and workers listed in MASTER_NODES / WORKER_NODES but missing from the cluster." >&2
  echo "  --prune    also drain and remove nodes no longer listed (one control plane per run)" >&2
  echo "  --dry-run  print the plan only" >&2
}

# Pure planner: no network, no jq, no globals. Each argument holds newline-separated lines:
#   $1 desired (config.env): "ROLE SPEC"           ROLE is master|worker, SPEC is VMID:HOSTNAME:IP:CORES:MEMORY_MB:DISK_GB
#   $2 cluster (kubectl):    "ROLE HOSTNAME IP"
#   $3 Proxmox VMs:          "VMID NAME"
# Prints one action per line:
#   add ROLE SPEC                       (masters before workers)
#   remove ROLE HOSTNAME VMID|- IP
#   error MESSAGE
compute_plan() {
  local desired="$1" cluster="$2" pve="$3"
  local role want spec vmid host ip name bad=false has_master=false masters_out=0 removes=()
  local -A pve_name=() name_count=() name_vmid=() in_cluster=() in_config=() cfg_vmid=() cfg_ip=()

  while read -r vmid name; do
    [[ -n "${vmid}" ]] || continue
    pve_name[${vmid}]="${name}"
    name_count[${name}]=$(( ${name_count[${name}]:-0} + 1 ))
    name_vmid[${name}]="${vmid}"
  done <<< "${pve}"

  while read -r role host ip; do
    [[ -n "${host}" ]] || continue
    in_cluster[${host}]=1
  done <<< "${cluster}"

  # Config must be consistent before anything else is planned.
  while read -r role spec; do
    [[ -n "${spec}" ]] || continue
    [[ "${role}" != master ]] || has_master=true
    IFS=':' read -r vmid host ip _ <<< "${spec}"
    if [[ -n "${cfg_vmid[${vmid}]:-}" ]]; then
      echo "error VMID ${vmid} is used by both ${cfg_vmid[${vmid}]} and ${host} in config.env"
      bad=true
    fi
    if [[ -n "${in_config[${host}]:-}" ]]; then
      echo "error hostname ${host} appears more than once in config.env"
      bad=true
    fi
    if [[ -n "${cfg_ip[${ip}]:-}" ]]; then
      echo "error IP ${ip} is used by both ${cfg_ip[${ip}]} and ${host} in config.env"
      bad=true
    fi
    cfg_vmid[${vmid}]="${host}"
    in_config[${host}]=1
    cfg_ip[${ip}]="${host}"
  done <<< "${desired}"
  if [[ "${has_master}" == false ]]; then
    echo "error config.env has no control-plane node in MASTER_NODES"
    bad=true
  fi
  [[ "${bad}" == false ]] || return 0

  while read -r role host ip; do
    [[ -n "${host}" && -z "${in_config[${host}]:-}" ]] || continue
    [[ "${role}" != master ]] || masters_out=$(( masters_out + 1 ))
    vmid="-"
    [[ "${name_count[${host}]:-0}" -ne 1 ]] || vmid="${name_vmid[${host}]}"
    removes+=("remove ${role} ${host} ${vmid} ${ip}")
  done <<< "${cluster}"
  if [[ "${masters_out}" -gt 1 ]]; then
    echo "error ${masters_out} control planes would be removed; remove one control plane per run"
    return 0
  fi

  for want in master worker; do
    while read -r role spec; do
      [[ "${role}" == "${want}" ]] || continue
      IFS=':' read -r vmid host _ <<< "${spec}"
      [[ -z "${in_cluster[${host}]:-}" ]] || continue
      if [[ -n "${pve_name[${vmid}]:-}" ]]; then
        echo "error VMID ${vmid} for new node ${host} already exists in Proxmox (${pve_name[${vmid}]})"
      else
        echo "add ${role} ${spec}"
      fi
    done <<< "${desired}"
  done

  [[ ${#removes[@]} -eq 0 ]] || printf '%s\n' "${removes[@]}"
}

main() {
  local prune=false dry_run=false arg
  for arg in "$@"; do
    case "${arg}" in
      --prune) prune=true ;;
      --dry-run) dry_run=true ;;
      *) usage; exit 1 ;;
    esac
  done

  source "${ROOT_DIR}/config.env"
  source "${ROOT_DIR}/lib/proxmox_api.sh"

  local cmd
  for cmd in curl jq ssh scp kubectl; do
    if ! command -v "${cmd}" &>/dev/null; then
      log_error "Required command '${cmd}' not found on Jump VM. Please install it first."
      exit 1
    fi
  done

  pve_login

  # Gather state: the only place kubectl / Proxmox output is parsed.
  local desired="" node cluster pve
  for node in "${MASTER_NODES[@]}"; do
    desired+="master ${node}"$'\n'
  done
  for node in "${WORKER_NODES[@]}"; do
    desired+="worker ${node}"$'\n'
  done
  cluster=$(kubectl get nodes -o json | jq -r '.items[]
    | "\(if (.metadata.labels // {}) | has("node-role.kubernetes.io/control-plane") then "master" else "worker" end) \(.metadata.name) \(first(.status.addresses[]? | select(.type == "InternalIP") | .address) // "-")"')
  pve=$(pve_api GET "/nodes/${PVE_NODE}/qemu" | jq -r '.data[] | "\(.vmid) \(.name // "-")"')

  local plan line has_error=false adds=() removes=()
  plan=$(compute_plan "${desired}" "${cluster}" "${pve}")
  while read -r line; do
    case "${line}" in
      error\ *) log_error "${line#error }"; has_error=true ;;
      add\ *) adds+=("${line}") ;;
      remove\ *) removes+=("${line}") ;;
    esac
  done <<< "${plan}"
  [[ "${has_error}" == false ]] || exit 1

  if [[ ${#adds[@]} -eq 0 && ${#removes[@]} -eq 0 ]]; then
    log_ok "Cluster nodes already match config.env. Nothing to do."
    exit 0
  fi

  log_info "Plan:"
  for line in "${adds[@]}"; do
    echo "  + ${line}"
  done
  for line in "${removes[@]}"; do
    if [[ "${prune}" == true ]]; then
      echo "  - ${line}"
    else
      echo "  - ${line} (needs --prune)"
    fi
  done
  [[ "${prune}" == true ]] || removes=()

  local control_planes
  control_planes=$(grep -c '^master ' <<< "${cluster}" || true)
  for line in "${adds[@]}" "${removes[@]}"; do
    case "${line}" in
      "add master "*) control_planes=$(( control_planes + 1 )) ;;
      "remove master "*) control_planes=$(( control_planes - 1 )) ;;
    esac
  done
  if (( control_planes % 2 == 0 )); then
    log_warn "This leaves ${control_planes} control planes: an even number tolerates no more failures than one fewer. An odd number is recommended."
  fi

  if [[ "${dry_run}" == true ]]; then
    log_info "Dry run: nothing changed."
    exit 0
  fi
  if [[ ${#adds[@]} -eq 0 && ${#removes[@]} -eq 0 ]]; then
    log_warn "Nothing to run without --prune."
    exit 0
  fi

  # Pre-flight for additions.
  local specs=() new_nodes=() existing_master_ip="" role host ip
  for line in "${adds[@]}"; do
    specs+=("${line##* }")
    parse_node_spec "${line##* }"
    new_nodes+=("node/${NODE_HOSTNAME}")
  done
  if [[ "${adds[*]}" == *"add master "* ]]; then
    if [[ -z "${CONTROL_PLANE_VIP:-}" ]]; then
      log_error "CONTROL_PLANE_VIP must be set in config.env to add control planes."
      exit 1
    fi
    local cluster_config
    cluster_config=$(kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}')
    if [[ ! "${cluster_config}" =~ controlPlaneEndpoint:\ *\"?[[:alnum:]] ]]; then
      log_error "This cluster was built without a virtual IP, so control planes cannot be added. Rebuild it: ./destroy.sh, set CONTROL_PLANE_VIP in config.env, ./deploy.sh."
      exit 1
    fi
    if [[ "${cluster_config}" != *"${CONTROL_PLANE_VIP}:6443"* ]]; then
      log_error "The cluster's control-plane endpoint is not ${CONTROL_PLANE_VIP}:6443. Set CONTROL_PLANE_VIP to the virtual IP the cluster was built with."
      exit 1
    fi
  fi
  if [[ ${#specs[@]} -gt 0 ]]; then
    while read -r role host ip; do
      if [[ "${role}" == master && "${ip}" != "-" && " ${removes[*]} " != *" ${host} "* ]]; then
        existing_master_ip="${ip}"
        break
      fi
    done <<< "${cluster}"
    if [[ -z "${existing_master_ip}" ]]; then
      log_error "No control plane with an InternalIP is left in the cluster to join new nodes to."
      exit 1
    fi
    local server_version
    server_version=$(kubectl version -o json | jq -r '.serverVersion.gitVersion // empty')
    if [[ "${server_version}" != "v${K8S_VERSION}" ]]; then
      log_error "Cluster runs ${server_version:-an unknown version}, but K8S_VERSION in config.env is ${K8S_VERSION}. Align them before adding nodes."
      exit 1
    fi
    if command -v ping &>/dev/null; then
      local spec
      for spec in "${specs[@]}"; do
        parse_node_spec "${spec}"
        if ping -c1 -W1 "${NODE_IP}" &>/dev/null; then
          log_error "IP ${NODE_IP} for new node ${NODE_HOSTNAME} already answers ping."
          exit 1
        fi
      done
    else
      log_warn "'ping' not found; skipping the check that new node IPs are free."
    fi
  fi

  # Confirm.
  local answer="" typed=() names=() vmid
  if [[ ${#removes[@]} -gt 0 ]]; then
    for line in "${removes[@]}"; do
      read -r _ _ host _ <<< "${line}"
      names+=("${host}")
    done
    read -r -a typed -p "Type the names of the nodes to remove (${names[*]}) to proceed: " || true
    if [[ "$(printf '%s\n' "${typed[@]}" | sort)" != "$(printf '%s\n' "${names[@]}" | sort)" ]]; then
      log_warn "Names did not match. Aborted; nothing changed."
      exit 1
    fi
  else
    read -r -p "Proceed? [y/N] " answer || true
    if [[ "${answer,,}" != y && "${answer,,}" != yes ]]; then
      log_warn "Aborted; nothing changed."
      exit 1
    fi
  fi

  # Additions first, so capacity exists before nodes are drained.
  if [[ ${#specs[@]} -gt 0 ]]; then
    bash "${ROOT_DIR}/scripts/01-prepare-template.sh"
    NO_RECREATE=1 bash "${ROOT_DIR}/scripts/02-provision-vms.sh" "${specs[@]}"
    bash "${ROOT_DIR}/scripts/03-install-k8s-prereqs.sh" "${specs[@]}"
    EXISTING_MASTER_IP="${existing_master_ip}" bash "${ROOT_DIR}/scripts/04-init-cluster.sh"
    kubectl wait --for=condition=Ready "${new_nodes[@]}" --timeout=300s
  fi

  local failed=false
  for line in "${removes[@]}"; do
    read -r _ role host vmid ip <<< "${line}"
    log_info "Draining ${host}..."
    if ! kubectl drain "${host}" --ignore-daemonsets --delete-emptydir-data --timeout=300s; then
      log_error "Drain of ${host} failed; the node and its VM are left in place, cordoned (kubectl uncordon ${host} to put it back in service)."
      failed=true
      continue
    fi
    if [[ "${role}" == master ]]; then
      log_info "Resetting control plane ${host} (removes its etcd member)..."
      # shortcut: no automatic etcd member removal for an unreachable control plane, add it if dead-node removal is needed
      if ! ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 "${VM_USER}@${ip}" "sudo kubeadm reset -f --cri-socket=unix:///var/run/crio/crio.sock"; then
        log_error "kubeadm reset on ${host} (${ip}) failed; the node may be unreachable. Its etcd member must be removed by hand from a surviving control plane (etcdctl member list / member remove) before the node is deleted. ${host} and its VM are left in place."
        failed=true
        continue
      fi
      # The virtual IP may have moved off the reset node; wait for the API to answer again.
      for _ in {1..30}; do
        kubectl get --raw=/readyz --request-timeout=5s &>/dev/null && break
        sleep 2
      done
    fi
    kubectl delete node "${host}"
    if [[ "${vmid}" == "-" ]]; then
      log_warn "No unique Proxmox VM named ${host} was found (missing or ambiguous); remove it by hand."
    else
      delete_vm "${vmid}" "${host}"
    fi
    ssh-keygen -R "${ip}" >/dev/null 2>&1 || true
    ssh-keygen -R "${host}" >/dev/null 2>&1 || true
    log_ok "Removed ${host}."
  done

  kubectl get nodes -o wide
  if [[ "${failed}" == true ]]; then
    log_error "Some nodes could not be removed; see above."
    exit 1
  fi
  log_ok "Scaling complete."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
