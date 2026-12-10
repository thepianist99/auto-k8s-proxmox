# auto-K8s-proxmox

Automated end-to-end provisioning of a multi-node Kubernetes cluster on **Proxmox VE** from an Ubuntu jumpbox using the Proxmox REST API, Cloud-Init, `kubeadm`, **CRI-O**, **Cilium CNI**, and **Metrics Server**. After the first deploy, `scale.sh` adds, removes and resizes nodes, including extra control planes behind a virtual IP.

> **Status of the scaling features:** `scale.sh`, the high-availability control plane and in-place resizing have been checked with the planner tests and stubbed dry runs only. They have **not yet been run against a real Proxmox host or cluster**. Use `./scale.sh --dry-run` first and try them on a cluster you can afford to rebuild.

## Architecture

- **1 Control Plane + 2 Worker Nodes** by default (configurable in `config.env`)
- **Highly available control plane (optional):** several control planes with stacked etcd behind a [kube-vip](https://kube-vip.io) virtual IP (`CONTROL_PLANE_VIP`)
- **Base OS:** Ubuntu 26.04 LTS (`resolute`) Cloud-Init template
- **Container Runtime:** CRI-O (automatically selects the latest available stable repo)
- **Kubernetes:** `v1.37.2` via `kubeadm` / `kubelet` / `kubectl`
- **CNI:** Cilium (standard mode alongside `kube-proxy`)
- **Add-ons:** Metrics Server

## Repository Structure

```text
.
├── config.env                  # Cluster, Proxmox, network, and version configuration
├── setup-jumpbox.sh            # Prepares the Ubuntu jumpbox with required tools & completion
├── deploy.sh                   # Runs the full end-to-end deployment (scripts 01–05)
├── destroy.sh                  # Stops and deletes the Kubernetes VMs (optional --with-template)
├── scale.sh                    # Adds/removes/resizes nodes to match MASTER_NODES / WORKER_NODES (--dry-run, --prune, --resize)
├── lib/
│   └── proxmox_api.sh          # Proxmox VE API helper functions and logging
├── scripts/
│   ├── 01-prepare-template.sh  # Syncs Proxmox NTP/TZ & creates Ubuntu Cloud-Init template
│   ├── 02-provision-vms.sh     # Clones template, configures Cloud-Init, resizes disks, boots VMs
│   ├── 03-install-k8s-prereqs.sh # Configures NTP, kernel modules, CRI-O, kubeadm/kubelet/kubectl
│   ├── 04-init-cluster.sh      # Initializes control plane, joins other control planes and workers, fetches kubeconfig
│   └── 05-install-addons.sh    # Installs Cilium CNI and Metrics Server via Helm
└── tests/
    └── plan_test.sh            # Unit tests for the scale.sh planner (bash tests/plan_test.sh)
```

## Prerequisites

1. A **Proxmox VE** host reachable over HTTPS (`:8006`) from your jumpbox.
2. An **Ubuntu jumpbox** on the same network/bridge as the target Kubernetes VMs.
3. Proxmox storage that supports `import` content (e.g., `local`) and VM disk storage (e.g., `local-lvm`).

## Quick Start

### 1. Clone the repository on your Ubuntu jumpbox

```bash
git clone https://github.com/thepianist99/auto-k8s-proxmox.git
cd auto-K8s-proxmox
```

### 2. Prepare the jumpbox

Run `setup-jumpbox.sh` to install `curl`, `jq`, `openssh-client`, `kubectl`, `helm`, `bash-completion` (including `k` alias completion), and generate an SSH keypair if one does not exist:

```bash
./setup-jumpbox.sh
source ~/.bashrc
```

### 3. Configure `config.env`

If your repo uses `config.env.example`, copy it first:

```bash
cp config.env.example config.env
```

Edit `config.env` and set your environment values:
- **Proxmox:** `PVE_HOST`, `PVE_NODE`, `PVE_USER`, `PVE_PASSWORD`, `PVE_STORAGE`, `PVE_IMPORT_STORAGE`, `PVE_BRIDGE`
- **Networking:** `GATEWAY`, `NETMASK_CIDR`, `DNS_SERVERS` (space-separated, e.g. `"1.1.1.1 8.8.8.8"`), `TIMEZONE`
- **Nodes:** `MASTER_NODES` (the first entry runs `kubeadm init`), `WORKER_NODES`
- **Control-plane virtual IP:** `CONTROL_PLANE_VIP`, a free IP on the node subnet outside DHCP, and `KUBE_VIP_VERSION`. Required for more than one control plane and must be set **before the first deploy**; it cannot be added to a running cluster. Leave it empty for a single control plane without a virtual IP. An older `config.env` with `MASTER_NODE="..."` still works as a single control plane.

> **Note:** Do not commit your real `PVE_PASSWORD` in `config.env` to Git.

### 4. Deploy the cluster

```bash
./deploy.sh
```

What `./deploy.sh` does:
1. Downloads the Ubuntu cloud image and creates the Proxmox VM template (skipped if `TEMPLATE_VMID` already exists).
2. Deletes any existing VMs with the configured node VMIDs (and cleans stale `~/.ssh/known_hosts` entries), clones the template, applies Cloud-Init, reboots, and waits for SSH.
3. Syncs timezone/NTP and installs CRI-O, `kubelet`, `kubeadm`, and `kubectl` on all nodes.
4. Initializes the Kubernetes control plane (with kube-vip when `CONTROL_PLANE_VIP` is set), copies `kubeconfig` to `~/.kube/config` on the jumpbox, joins the other control planes, then the worker nodes.
5. Installs Cilium CNI and Metrics Server, then waits for all nodes to become `Ready`.

### 5. Verify the cluster

```bash
kubectl get nodes -o wide
kubectl get pods -A
```

### 6. Install Skyhook Radar (optional)

```bash
curl -fsSL https://raw.githubusercontent.com/skyhook-io/radar/main/install.sh | bash
```

then run radar so it can be accessed from any host

```bash
radar --listen-address=0.0.0.0
```

## Teardown

To stop and delete all Kubernetes VMs (while keeping the Ubuntu Cloud-Init template for fast re-deployments):

```bash
./destroy.sh
```

To also delete the Ubuntu Cloud-Init template:

```bash
./destroy.sh --with-template
```

## Scaling

`config.env` is the desired state. To add or remove nodes after the first deploy, edit `MASTER_NODES` / `WORKER_NODES` and run:

```bash
./scale.sh --dry-run   # show the plan only
./scale.sh             # add missing nodes
./scale.sh --prune     # also drain and remove nodes no longer in config.env
./scale.sh --resize    # also apply changed cores, memory or disk to existing nodes
```

The flags combine (`./scale.sh --prune --resize`). In one run, additions happen first, then resizes, then removals. Do not re-run `./deploy.sh` to change a running cluster: it deletes and rebuilds every configured VM.

Example: add a third worker by appending one line, then run `./scale.sh`.

```bash
WORKER_NODES=(
  "202:k8s-worker-01:192.168.1.102:2:4096:100"
  "203:k8s-worker-02:192.168.1.103:2:4096:100"
  "204:k8s-worker-03:192.168.1.104:2:4096:100"   # new
)
```

Before it changes anything, `scale.sh` checks that:

- no two nodes in `config.env` share a VMID, hostname or IP;
- a new node's VMID is free in Proxmox and its IP does not answer a ping;
- `K8S_VERSION` in `config.env` matches the version the cluster is running.

- New nodes are provisioned, prepared and joined (control planes before workers), then `scale.sh` waits for them to be `Ready`. Additions run before removals.
- Without `--prune`, nodes missing from `config.env` are only listed as `(needs --prune)`.
- Removal drains the node, deletes it from Kubernetes, then deletes the Proxmox VM whose name equals the hostname. If no single VM matches, the VM is left for you to delete by hand. A node that fails to drain is left in place.
- Confirmation: additions ask `Proceed? [y/N]`; when removals will run you must type the exact names of the nodes being removed.
- If a new node's VMID already exists in Proxmox, `scale.sh` refuses and stops; it never deletes an existing VM to make room.

### Control planes

A highly available cluster is set up at the first deploy, with a virtual IP and an odd number of control planes:

```bash
CONTROL_PLANE_VIP="192.168.1.100"
MASTER_NODES=(
  "201:k8s-master-01:192.168.1.101:2:4096:100"
  "211:k8s-master-02:192.168.1.111:2:4096:100"
  "212:k8s-master-03:192.168.1.112:2:4096:100"
)
```

kube-vip runs as a static pod on every control plane and holds the virtual IP (ARP mode), so the kubeconfig and all nodes reach the API at `CONTROL_PLANE_VIP:6443`.

- **Add one:** append it to `MASTER_NODES` and run `./scale.sh`. This needs `CONTROL_PLANE_VIP`, and the cluster must have been deployed with it. A cluster built without a virtual IP cannot get more control planes: rebuild it (`./destroy.sh`, set `CONTROL_PLANE_VIP`, `./deploy.sh`). Worker scaling works either way.
- **Use an odd number** (1, 3, 5): etcd needs a majority, so 4 control planes tolerate no more failures than 3. `scale.sh` warns when the result is even.
- **Remove one per run:** delete it from `MASTER_NODES` and run `./scale.sh --prune`. The node is drained, `kubeadm reset` runs on it over SSH (which removes its etcd member), then it is deleted like a worker.
- **Unreachable control plane:** if `kubeadm reset` cannot run, the node and its VM are left in place. Remove its etcd member by hand from a surviving control plane (`etcdctl member list`, then `etcdctl member remove <id>`), then delete the node (`kubectl delete node <name>`) and its VM by hand.

### Resizing nodes

Edit the cores, memory or disk in a node's spec in `MASTER_NODES` / `WORKER_NODES` and run `./scale.sh --resize`.

- Nodes are resized one at a time, control planes first: drained, resized in Proxmox, stopped and started (cloud-init grows the root filesystem at boot), then uncordoned once `Ready`. Resizes run after additions and before removals.
- Disks only grow; a smaller disk in `config.env` is an error.
- With a single control plane the Kubernetes API is down while that node restarts.
- If a node does not come back, `scale.sh` stops there: no further nodes are resized and none are removed.
- Without `--resize`, pending resizes are listed as `(needs --resize)`; `--dry-run` shows them too.

## Tests

The logic that decides what `scale.sh` will add, resize or remove is covered by a plain-Bash test that needs no Proxmox host, cluster or `jq`:

```bash
bash tests/plan_test.sh
```

## Changes from the original project

- **`scale.sh` (new):** add, remove (`--prune`) and resize (`--resize`) nodes after the first deploy, with a `--dry-run` plan.
- **High-availability control plane:** `MASTER_NODES` replaces `MASTER_NODE` (old configs still load), with `CONTROL_PLANE_VIP` and `KUBE_VIP_VERSION` for the kube-vip virtual IP.
- **`scripts/02` and `03`** accept an optional list of nodes, so `scale.sh` can prepare only the new ones; `./deploy.sh` behaves as before.
- **`scripts/04`** joins extra control planes, and never runs `kubeadm init` when called by `scale.sh`.
- **Timezone fix:** `TIMEZONE` from `config.env` now reaches the nodes; before, they always got `Asia/Kolkata`.
- **`.gitattributes`** forces LF line endings, so the scripts run when the repo is checked out on Windows.
- **`tests/plan_test.sh` (new).**
