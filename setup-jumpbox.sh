#!/usr/bin/env bash
# ==============================================================================
# setup-jumpbox.sh
# Prepares an Ubuntu jumpbox with all prerequisites needed to run deploy.sh
# ==============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${ROOT_DIR}/config.env" ]]; then
  # shellcheck source=config.env
  source "${ROOT_DIR}/config.env"
fi

K8S_MINOR="${K8S_MINOR:-1.37}"
VM_SSH_PUBKEY_PATH="${VM_SSH_PUBKEY_PATH:-${HOME}/.ssh/id_rsa.pub}"

log_info() { echo -e "\033[0;34m[INFO]\033[0m  $*"; }
log_ok()   { echo -e "\033[0;32m[OK]\033[0m    $*"; }
log_warn() { echo -e "\033[0;33m[WARN]\033[0m  $*"; }
log_error(){ echo -e "\033[0;31m[ERROR]\033[0m $*" >&2; }

SUDO=""
if [[ "${EUID}" -ne 0 ]]; then
  if command -v sudo &>/dev/null; then
    SUDO="sudo"
  else
    log_error "This script requires root privileges or sudo."
    exit 1
  fi
fi

# 1. Install base packages
log_info "Updating apt cache and installing base packages (curl, jq, openssh-client, gnupg)..."
${SUDO} apt-get update -qq
${SUDO} apt-get install -y -qq curl jq openssh-client ca-certificates gnupg apt-transport-https bash-completion

# 2. Install kubectl
if command -v kubectl &>/dev/null; then
  log_ok "kubectl is already installed: $(kubectl version --client --short 2>/dev/null || kubectl version --client | head -n1)"
else
  log_info "Installing kubectl (Kubernetes v${K8S_MINOR})..."
  ${SUDO} mkdir -p -m 755 /etc/apt/keyrings
  curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/Release.key" \
    | ${SUDO} gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  ${SUDO} chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg

  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/ /" \
    | ${SUDO} tee /etc/apt/sources.list.d/kubernetes.list >/dev/null
  ${SUDO} chmod 644 /etc/apt/sources.list.d/kubernetes.list

  ${SUDO} apt-get update -qq
  ${SUDO} apt-get install -y -qq kubectl
  log_ok "kubectl installed."
fi

# 3. Install Helm
if command -v helm &>/dev/null; then
  log_ok "helm is already installed: $(helm version --short)"
else
  log_info "Installing Helm 3..."
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
  log_ok "helm installed."
fi

# 4. Ensure SSH keypair exists
if [[ ! -f "${VM_SSH_PUBKEY_PATH}" ]]; then
  key_path="${VM_SSH_PUBKEY_PATH%.pub}"
  log_warn "SSH public key not found at ${VM_SSH_PUBKEY_PATH}. Generating a new keypair..."
  mkdir -p "$(dirname "${key_path}")"
  chmod 700 "$(dirname "${key_path}")"
  ssh-keygen -t rsa -b 4096 -N "" -f "${key_path}"
  log_ok "Generated SSH keypair at ${key_path}."
else
  log_ok "SSH public key found at ${VM_SSH_PUBKEY_PATH}."
fi

# 5. Configure bash auto-completion for kubectl and helm
log_info "Configuring bash auto-completion for kubectl and helm..."
kubectl completion bash | ${SUDO} tee /etc/bash_completion.d/kubectl >/dev/null
helm completion bash | ${SUDO} tee /etc/bash_completion.d/helm >/dev/null

if ! grep -q "alias k=kubectl" "${HOME}/.bashrc" 2>/dev/null; then
  cat <<'BASHRC' >> "${HOME}/.bashrc"

# Kubernetes & Helm auto-completion
source /usr/share/bash-completion/bash_completion 2>/dev/null || true
alias k=kubectl
complete -o default -F __start_kubectl k
BASHRC
fi

# 6. Final verification
log_info "Verifying all required commands..."
for cmd in curl jq ssh scp helm kubectl; do
  if ! command -v "${cmd}" &>/dev/null; then
    log_error "Verification failed: '${cmd}' not found."
    exit 1
  fi
done

log_ok "Ubuntu jumpbox is ready! You can now configure config.env and run ./deploy.sh."
