#!/usr/bin/env bash
# ==============================================================================
# 05-install-addons.sh
# Installs Cilium CNI (standard mode alongside kube-proxy) and Metrics Server.
# No Kubernetes Dashboard is installed.
# ==============================================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

source "${ROOT_DIR}/config.env"
source "${ROOT_DIR}/lib/proxmox_api.sh"

for cmd in helm kubectl; do
  if ! command -v "${cmd}" &>/dev/null; then
    log_error "'${cmd}' is required on the Jump VM. Please install it first."
    exit 1
  fi
done

# 1. Install Cilium CNI (standard mode alongside kube-proxy)
log_info "Adding Cilium Helm repository..."
helm repo add cilium https://helm.cilium.io/ --force-update >/dev/null

log_info "Installing Cilium ${CILIUM_VERSION} (standard mode alongside kube-proxy)..."
helm upgrade --install cilium cilium/cilium \
  --version "${CILIUM_VERSION}" \
  --namespace kube-system \
  --set kubeProxyReplacement=false \
  --set ipam.mode=cluster-pool \
  --set "ipam.operator.clusterPoolIPv4PodCIDRList={${POD_CIDR}}" \
  --wait

log_ok "Cilium CNI installed."

# 2. Install Metrics Server
log_info "Adding Metrics Server Helm repository..."
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ --force-update >/dev/null

log_info "Installing Metrics Server ${METRICS_SERVER_VERSION}..."
helm upgrade --install metrics-server metrics-server/metrics-server \
  --version "${METRICS_SERVER_VERSION}" \
  --namespace kube-system \
  --set "args={--kubelet-insecure-tls}" \
  --wait

log_ok "Metrics Server installed."

# 3. Verify cluster nodes
log_info "Waiting for all nodes to be Ready..."
kubectl wait --for=condition=Ready nodes --all --timeout=180s
kubectl get nodes -o wide
log_ok "Cluster addons installed and all nodes are Ready!"
