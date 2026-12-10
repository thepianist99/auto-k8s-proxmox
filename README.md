# auto-K8s-proxmox

Automated end-to-end provisioning of a multi-node Kubernetes cluster on **Proxmox VE** from an Ubuntu jumpbox using the Proxmox REST API, Cloud-Init, `kubeadm`, **CRI-O**, **Cilium CNI**, and **Metrics Server**.

## Architecture

- **1 Control Plane + 2 Worker Nodes** (configurable in `config.env`)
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
├── scale.sh                    # Adds/removes worker nodes to match WORKER_NODES (--dry-run, --prune)
├── lib/
│   └── proxmox_api.sh          # Proxmox VE API helper functions and logging
├── scripts/
│   ├── 01-prepare-template.sh  # Syncs Proxmox NTP/TZ & creates Ubuntu Cloud-Init template
│   ├── 02-provision-vms.sh     # Clones template, configures Cloud-Init, resizes disks, boots VMs
│   ├── 03-install-k8s-prereqs.sh # Configures NTP, kernel modules, CRI-O, kubeadm/kubelet/kubectl
│   ├── 04-init-cluster.sh      # Initializes control plane, joins workers, fetches kubeconfig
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
- **Nodes:** `MASTER_NODE`, `WORKER_NODES`

> **Note:** Do not commit your real `PVE_PASSWORD` in `config.env` to Git.

### 4. Deploy the cluster

```bash
./deploy.sh
```

What `./deploy.sh` does:
1. Downloads the Ubuntu cloud image and creates the Proxmox VM template (skipped if `TEMPLATE_VMID` already exists).
2. Deletes any existing VMs with the configured node VMIDs (and cleans stale `~/.ssh/known_hosts` entries), clones the template, applies Cloud-Init, reboots, and waits for SSH.
3. Syncs timezone/NTP and installs CRI-O, `kubelet`, `kubeadm`, and `kubectl` on all nodes.
4. Initializes the Kubernetes control plane, copies `kubeconfig` to `~/.kube/config` on the jumpbox, and joins the worker nodes.
5. Installs Cilium CNI and Metrics Server, then waits for all nodes to become `Ready`.

### 5. Verify the cluster

```bash
kubectl get nodes -o wide
kubectl get pods -A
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

## Scaling workers

`config.env` is the desired state. To add or remove workers after the first deploy, edit `WORKER_NODES` and run:

```bash
./scale.sh --dry-run   # show the plan only
./scale.sh             # add missing workers
./scale.sh --prune     # also drain and remove workers no longer in WORKER_NODES
```

- New workers are provisioned, prepared and joined, then `scale.sh` waits for them to be `Ready`. Additions run before removals.
- Without `--prune`, workers missing from `config.env` are only listed as `(needs --prune)`.
- Removal drains the node, deletes it from Kubernetes, then deletes the Proxmox VM whose name equals the hostname. If no single VM matches, the VM is left for you to delete by hand. A node that fails to drain is left in place.
- Confirmation: additions ask `Proceed? [y/N]`; when removals will run you must type the exact names of the nodes being removed.
- If a new node's VMID already exists in Proxmox, `scale.sh` refuses and stops; it never deletes an existing VM to make room.
- The control plane is not changed by `scale.sh`.

### 6. Install Skyhook Radar

```bash
curl -fsSL https://raw.githubusercontent.com/skyhook-io/radar/main/install.sh | bash
```

then run radar so it can be accessed from any host

```bash
radar --listen-address=0.0.0.0
```
