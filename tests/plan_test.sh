#!/usr/bin/env bash
# ==============================================================================
# tests/plan_test.sh
# Unit tests for compute_plan in scale.sh. Pure bash: no cluster, Proxmox or jq.
# Usage: bash tests/plan_test.sh
# ==============================================================================

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scale.sh"

PASS=0
FAIL=0

# check NAME EXPECTED DESIRED CLUSTER PVE
check() {
  local name="$1" expected="$2" actual
  actual=$(compute_plan "$3" "$4" "$5")
  if [[ "${actual}" == "${expected}" ]]; then
    PASS=$((PASS + 1))
    echo "PASS ${name}"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL ${name}"
    echo "  expected: ${expected}"
    echo "  actual:   ${actual}"
  fi
}

M="master 201:k8s-master-01:10.0.0.101:2:4096:100"
W1="worker 202:k8s-worker-01:10.0.0.102:2:4096:100"
W2="worker 203:k8s-worker-02:10.0.0.103:2:4096:100"
W3="worker 204:k8s-worker-03:10.0.0.104:2:4096:100"
DESIRED="${M}"$'\n'"${W1}"$'\n'"${W2}"

CLUSTER="master k8s-master-01 10.0.0.101
worker k8s-worker-01 10.0.0.102
worker k8s-worker-02 10.0.0.103"

PVE="9000 ubuntu-2604-k8s-tmpl
201 k8s-master-01
202 k8s-worker-01
203 k8s-worker-02"

check "nothing to do" "" "${DESIRED}" "${CLUSTER}" "${PVE}"

check "empty inputs" "error config.env has no control-plane node in MASTER_NODES" "" "" ""

check "add one worker" \
  "add worker 204:k8s-worker-03:10.0.0.104:2:4096:100" \
  "${DESIRED}"$'\n'"${W3}" "${CLUSTER}" "${PVE}"

check "remove worker with unique VM" \
  "remove worker k8s-worker-02 203 10.0.0.103" \
  "${M}"$'\n'"${W1}" "${CLUSTER}" "${PVE}"

check "remove worker with no VM match" \
  "remove worker k8s-worker-02 - 10.0.0.103" \
  "${M}"$'\n'"${W1}" "${CLUSTER}" "9000 ubuntu-2604-k8s-tmpl
201 k8s-master-01
202 k8s-worker-01"

check "remove worker with two VMs of the same name" \
  "remove worker k8s-worker-02 - 10.0.0.103" \
  "${M}"$'\n'"${W1}" "${CLUSTER}" "${PVE}"$'\n'"303 k8s-worker-02"

check "add and remove together" \
  "add worker 204:k8s-worker-03:10.0.0.104:2:4096:100
remove worker k8s-worker-02 203 10.0.0.103" \
  "${M}"$'\n'"${W1}"$'\n'"${W3}" "${CLUSTER}" "${PVE}"

check "add whose VMID is taken in Proxmox" \
  "error VMID 9000 for new node k8s-worker-03 already exists in Proxmox (ubuntu-2604-k8s-tmpl)" \
  "${DESIRED}"$'\n'"worker 9000:k8s-worker-03:10.0.0.104:2:4096:100" "${CLUSTER}" "${PVE}"

check "duplicate VMID in config" \
  "error VMID 202 is used by both k8s-worker-01 and k8s-worker-09 in config.env" \
  "${DESIRED}"$'\n'"worker 202:k8s-worker-09:10.0.0.109:2:4096:100" "${CLUSTER}" "${PVE}"

check "duplicate hostname in config" \
  "error hostname k8s-worker-01 appears more than once in config.env" \
  "${DESIRED}"$'\n'"worker 204:k8s-worker-01:10.0.0.104:2:4096:100" "${CLUSTER}" "${PVE}"

check "duplicate IP in config (master and worker)" \
  "error IP 10.0.0.101 is used by both k8s-master-01 and k8s-worker-03 in config.env" \
  "${DESIRED}"$'\n'"worker 204:k8s-worker-03:10.0.0.101:2:4096:100" "${CLUSTER}" "${PVE}"

check "masters in config or cluster are planned" \
  "add master 210:k8s-master-02:10.0.0.110:2:4096:100
remove master k8s-master-old - 10.0.0.99" \
  "${DESIRED}"$'\n'"master 210:k8s-master-02:10.0.0.110:2:4096:100" \
  "${CLUSTER}"$'\n'"master k8s-master-old 10.0.0.99" "${PVE}"

M2="master 205:k8s-master-02:10.0.0.105:2:4096:100"
M3="master 206:k8s-master-03:10.0.0.106:2:4096:100"
CLUSTER3="${CLUSTER}
master k8s-master-02 10.0.0.105
master k8s-master-03 10.0.0.106"
PVE3="${PVE}
205 k8s-master-02
206 k8s-master-03"

check "add a master" \
  "add master 205:k8s-master-02:10.0.0.105:2:4096:100" \
  "${DESIRED}"$'\n'"${M2}" "${CLUSTER}" "${PVE}"

check "remove a master" \
  "remove master k8s-master-03 206 10.0.0.106" \
  "${DESIRED}"$'\n'"${M2}" "${CLUSTER3}" "${PVE3}"

check "masters are added before workers" \
  "add master 205:k8s-master-02:10.0.0.105:2:4096:100
add worker 204:k8s-worker-03:10.0.0.104:2:4096:100" \
  "${DESIRED}"$'\n'"${W3}"$'\n'"${M2}" "${CLUSTER}" "${PVE}"

check "two master removals" \
  "error 2 control planes would be removed; remove one control plane per run" \
  "${DESIRED}" "${CLUSTER3}" "${PVE3}"

check "config with no master" \
  "error config.env has no control-plane node in MASTER_NODES" \
  "${W1}"$'\n'"${W2}" "${CLUSTER}" "${PVE}"

check "master add whose VMID is taken in Proxmox" \
  "error VMID 9000 for new node k8s-master-02 already exists in Proxmox (ubuntu-2604-k8s-tmpl)" \
  "${DESIRED}"$'\n'"master 9000:k8s-master-02:10.0.0.105:2:4096:100" "${CLUSTER}" "${PVE}"

echo "${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
