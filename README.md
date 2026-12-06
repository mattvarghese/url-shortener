# url-shortener

A URL shortener built from the ground up on a self-hosted **Raspberry Pi 3B** cluster running **K3s**. This repository documents and automates the full stack step by step—from bare Raspberry Pi hardware and OS imaging up through Kubernetes orchestration.

---

## Repository Layout

```text
.
├── hosts.ini          # Single source of truth for cluster topology & Ansible vars
├── ansible.cfg        # Default Ansible config (inventory, forks=10, timeout=60s)
├── pi-cluster/        # Phase 1: Pi imaging, OS setup, SSH/Ansible, & cluster scripts
└── k3s/               # Phase 2: Pi 3B hardening, lean K3s install, & infra node setup
```

---

## Follow Along

### Phase 1 — Raspberry Pi Cluster Bring-Up ([`pi-cluster/`](pi-cluster/))

Sets up the physical network, flashes Ubuntu 26.04 Server (`arm64`) onto a base microSD card, strips snaps, clones and generalizes the image across all nodes, assigns hostnames, and configures passwordless SSH/sudo and Ansible.

- **Full walkthrough:** [`pi-cluster/pi-cluster.md`](pi-cluster/pi-cluster.md)
- **Cluster utility scripts** (all read [`hosts.ini`](hosts.ini) dynamically):
  - `pi-cluster/broadcast.sh <cmd>` — run a command across all Pis in parallel via Ansible.
  - `pi-cluster/serialcast.sh <cmd>` — run a command serially over SSH with live streaming output.
  - `pi-cluster/update.sh` / `pi-cluster/update-parallel.sh` — run `sudo myupdate.sh` serially or in parallel (with per-node logs in `/tmp`).
  - `pi-cluster/bulk-scp-up.sh` / `pi-cluster/bulk-scp-down.sh` — copy files to or from every Pi.
  - `pi-cluster/shutdown.sh` / `pi-cluster/restart-staggered.sh` — confirmed cluster shutdown or staggered reboots.

### Phase 2 — K3s Cluster Setup ([`k3s/`](k3s/))

Turns the hardened Raspberry Pi 3B nodes into a memory-tuned K3s cluster using a 3-tier node split designed for 1 GB RAM boards:

- **Control plane (`[k3s_master]`):** Runs a pure headless `k3s server` (`disable-agent: true`, default Traefik/ServiceLB/`metrics-server` disabled, plus `zram` compressed RAM swap) so no local `kubelet`/`containerd` or pods starve the 1 GB master.
- **Infra / Edge (`[k3s_infra]`):** Dedicated worker node running **Traefik v3** (bound directly to ports `80`/`443` via `hostNetwork`) and **`metrics-server`**, keeping ingress and metrics off the master and compute nodes.
- **Compute workers (remaining `[k3s_workers]`):** Dedicated to application workloads with kubelet memory reservation and eviction guardrails (`system-reserved`, `kube-reserved`, `eviction-hard`).

- **Full walkthrough & prerequisites:** [`k3s/README.md`](k3s/README.md)
- **Playbooks** (run from the repository root):
  ```bash
  ansible-playbook k3s/pre-k3s-hardening.yml   # cgroups check, stop Docker/containerd, gpu_mem=16, swap off, staggered reboots
  ansible-playbook k3s/install-k3s.yml         # lean K3s server + workers (serial batches of 3) + fetch kubeconfig
  ansible-playbook k3s/setup-infra.yml         # label/taint infra node + deploy Traefik & metrics-server from k3s/infra/
  ```

---

## Adapting to Any Cluster Size (5 Pis, 25 Pis, etc.)

The number of Raspberry Pis is **not fixed to 10**. All scripts in `pi-cluster/` and all playbooks in `k3s/` dynamically read their node lists from [`hosts.ini`](hosts.ini).

To run this framework on a different cluster size (e.g., 5 Pis or 25 Pis):

1. **Edit [`hosts.ini`](hosts.ini):**
   - List all of your nodes under `[pis]`.
   - Pick **1 node** (ideally your coolest/best-ventilated node) for `[k3s_master]`.
   - List all remaining nodes under `[k3s_workers]`.
   - Pick **1 worker** from `[k3s_workers]` for `[k3s_infra]`.
   - Adjust `ansible_user` or `ansible_ssh_private_key_file` under `[all:vars]` if your SSH setup differs.
2. **Optionally tune [`ansible.cfg`](ansible.cfg):**
   - `forks = 10` caps how many hosts Ansible runs in parallel (it is not a hard node limit). With 5 Pis it works out of the box; with 25 Pis it will run in waves of 10, or you can raise `forks` if your network/router handles it.
3. **Minimum cluster size:**
   - The 3-tier layout (`master` + dedicated `infra` + compute workers) requires at least **3 Pis** (1 master, 1 infra, 1+ compute workers).
   - On a **2-Pi** setup, you can still use Phase 1 and `install-k3s.yml`, and either skip `setup-infra.yml` or remove the `NoSchedule` taint in [`k3s/setup-infra.yml`](k3s/setup-infra.yml) so the single worker runs both infra and app pods.
