#!/usr/bin/env bash
# ==============================================================================
# 04-init-cluster.sh
# Initializes the Kubernetes control plane on the first master (with kube-proxy
# & taint), joins the other masters (stacked etcd behind the kube-vip virtual IP
# CONTROL_PLANE_VIP), joins Worker nodes, and fetches kubeconfig to the Jump VM.
# With EXISTING_MASTER_IP set (scale.sh), init and the kubeconfig copy are
# skipped and that control plane issues the join commands.
# ==============================================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

# Prints the kube-vip static pod manifest (ARP mode, control plane only).
# $1: host path of the kubeconfig kube-vip uses, $2: network interface for the VIP.
kube_vip_manifest() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: kube-vip
  namespace: kube-system
spec:
  containers:
  - name: kube-vip
    image: ghcr.io/kube-vip/kube-vip:${KUBE_VIP_VERSION}
    imagePullPolicy: IfNotPresent
    args:
    - manager
    env:
    - name: vip_arp
      value: "true"
    - name: port
      value: "6443"
    - name: vip_interface
      value: $2
    - name: vip_subnet
      value: "32"
    - name: cp_enable
      value: "true"
    - name: cp_namespace
      value: kube-system
    - name: vip_ddns
      value: "false"
    - name: vip_leaderelection
      value: "true"
    - name: vip_leaseduration
      value: "5"
    - name: vip_renewdeadline
      value: "3"
    - name: vip_retryperiod
      value: "1"
    - name: address
      value: ${CONTROL_PLANE_VIP}
    securityContext:
      capabilities:
        add:
        - NET_ADMIN
        - NET_RAW
    volumeMounts:
    - mountPath: /etc/kubernetes/admin.conf
      name: kubeconfig
  hostAliases:
  - hostnames:
    - kubernetes
    ip: 127.0.0.1
  hostNetwork: true
  volumes:
  - name: kubeconfig
    hostPath:
      path: $1
EOF
}

# Writes the kube-vip manifest on a node, bound to the node's default-route interface.
# $1: node IP, $2: host path of the kubeconfig.
write_kube_vip() {
  local iface
  iface=$(ssh -o StrictHostKeyChecking=no "${VM_USER}@$1" "ip -o -4 route show default | awk '{print \$5; exit}'")
  if [[ -z "${iface}" ]]; then
    log_error "No default-route interface found on $1 for kube-vip."
    exit 1
  fi
  kube_vip_manifest "$2" "${iface}" | ssh -o StrictHostKeyChecking=no "${VM_USER}@$1" \
    "sudo mkdir -p /etc/kubernetes/manifests && sudo tee /etc/kubernetes/manifests/kube-vip.yaml >/dev/null"
}

if [[ -n "${EXISTING_MASTER_IP:-}" ]]; then
  CP_IP="${EXISTING_MASTER_IP}"
  JOIN_MASTERS=("${MASTER_NODES[@]}")
else
  parse_node_spec "${MASTER_NODES[0]}"
  CP_IP="${NODE_IP}"
  JOIN_MASTERS=("${MASTER_NODES[@]:1}")

  if ssh -o StrictHostKeyChecking=no "${VM_USER}@${CP_IP}" "test -f /etc/kubernetes/admin.conf"; then
    log_info "Control plane already initialized on ${NODE_HOSTNAME}. Skipping kubeadm init."
  else
    log_info "Initializing Kubernetes ${K8S_VERSION} control plane on ${NODE_HOSTNAME} (${CP_IP})..."
    if [[ -n "${CONTROL_PLANE_VIP:-}" ]]; then
      # Kubernetes >= 1.29: admin.conf has no rights until init finishes, so kube-vip starts on super-admin.conf.
      write_kube_vip "${CP_IP}" /etc/kubernetes/super-admin.conf
    fi

    ssh -o StrictHostKeyChecking=no "${VM_USER}@${CP_IP}" \
      "K8S_VERSION='${K8S_VERSION}' POD_CIDR='${POD_CIDR}' SERVICE_CIDR='${SERVICE_CIDR}' MASTER_IP='${CP_IP}' CONTROL_PLANE_VIP='${CONTROL_PLANE_VIP:-}' bash -s" <<'EOF'
set -euo pipefail

sudo kubeadm init \
  --kubernetes-version="v${K8S_VERSION}" \
  --cri-socket="unix:///var/run/crio/crio.sock" \
  --pod-network-cidr="${POD_CIDR}" \
  --service-cidr="${SERVICE_CIDR}" \
  --apiserver-advertise-address="${MASTER_IP}" \
  ${CONTROL_PLANE_VIP:+--control-plane-endpoint="${CONTROL_PLANE_VIP}:6443" --upload-certs}

mkdir -p "${HOME}/.kube"
sudo cp -f /etc/kubernetes/admin.conf "${HOME}/.kube/config"
sudo chown "$(id -u):$(id -g)" "${HOME}/.kube/config"
EOF

    if [[ -n "${CONTROL_PLANE_VIP:-}" ]]; then
      write_kube_vip "${CP_IP}" /etc/kubernetes/admin.conf
    fi
  fi

  log_info "Copying kubeconfig to Jump VM (${HOME}/.kube/config)..."
  mkdir -p "${HOME}/.kube"
  scp -o StrictHostKeyChecking=no "${VM_USER}@${CP_IP}:~/.kube/config" "${HOME}/.kube/config"
  chmod 600 "${HOME}/.kube/config"
fi

for master in "${JOIN_MASTERS[@]}"; do
  parse_node_spec "${master}"
  if ssh -o StrictHostKeyChecking=no "${VM_USER}@${NODE_IP}" "test -f /etc/kubernetes/kubelet.conf"; then
    log_info "Control plane ${NODE_HOSTNAME} already joined. Skipping."
    continue
  fi
  if [[ -z "${CONTROL_PLANE_VIP:-}" ]]; then
    log_error "Cannot join control plane ${NODE_HOSTNAME}: CONTROL_PLANE_VIP is empty. More than one control plane needs a virtual IP."
    exit 1
  fi
  log_info "Joining control plane ${NODE_HOSTNAME} (${NODE_IP}) to the cluster..."
  JOIN_CMD=$(ssh -o StrictHostKeyChecking=no "${VM_USER}@${CP_IP}" "sudo kubeadm token create --print-join-command")
  CERT_KEY=$(ssh -o StrictHostKeyChecking=no "${VM_USER}@${CP_IP}" "set -o pipefail; sudo kubeadm init phase upload-certs --upload-certs | tail -n1")
  ssh -o StrictHostKeyChecking=no "${VM_USER}@${NODE_IP}" \
    "sudo ${JOIN_CMD} --control-plane --certificate-key ${CERT_KEY} --apiserver-advertise-address ${NODE_IP} --cri-socket=unix:///var/run/crio/crio.sock"
  # Only after the join: kubeadm join refuses a non-empty manifests directory.
  write_kube_vip "${NODE_IP}" /etc/kubernetes/admin.conf
  log_ok "Control plane ${NODE_HOSTNAME} joined."
done

log_info "Generating kubeadm join command..."
JOIN_CMD=$(ssh -o StrictHostKeyChecking=no "${VM_USER}@${CP_IP}" "sudo kubeadm token create --print-join-command")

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

log_ok "Kubernetes cluster initialized with ${#MASTER_NODES[@]} control plane(s); control-plane nodes remain tainted (NoSchedule)."
