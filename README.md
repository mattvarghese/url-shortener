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
- **Cluster utility scripts** (all read [`hosts.ini`](hosts.ini) dynamically via shared helper `pi-cluster/_inventory.sh`, respecting `[all:vars]` `ansible_user`, `ansible_ssh_private_key_file`, and per-host `ansible_host`/`ansible_user` overrides):
  - `pi-cluster/broadcast.sh <cmd>` — run a command across all Pis in parallel via Ansible.
  - `pi-cluster/serialcast.sh <cmd>` — run a command serially over SSH with live streaming output.
  - `pi-cluster/status.sh [--brief]` — display live OS health, system/hardening state (Docker, sysctls, swap, `gpu_mem=16`, `journald` cap), installed component versions (K3s, Traefik, `metrics-server`, bundled add-ons, `kubectl`), and live K3s/Traefik/`metrics-server` status checks across all Pis (including agentless control-plane nodes).
  - `pi-cluster/update-parallel.sh` (preferred) / `pi-cluster/update-serial.sh` — run `sudo /usr/local/bin/myupdate.sh` across all Pis; prefer `update-parallel.sh` (much faster, with per-node logs in a private `/tmp/pi-update-*` directory) over `update-serial.sh` (one node at a time with live streaming output).
  - `pi-cluster/update-k3s.sh` — interactively select versions and upgrade K3s (master -> workers staggered >= 60s), Traefik, `metrics-server`, and workstation `kubectl` with SQLite checkpoint & rollback support (`--check`, `--rollback`).
  - `pi-cluster/bulk-scp-up.sh` / `pi-cluster/bulk-scp-down.sh` — copy files to or from every Pi.
  - `pi-cluster/shutdown.sh [args...]` — confirmed cluster shutdown (defaults to `-h now`, or pass e.g. `-r now`, `-r +1`, `-c`).
  - `pi-cluster/restart-staggered.sh [-y] [interval_minutes]` — confirmed staggered reboots (default 5 minutes apart).

### Phase 2 — K3s Cluster Setup ([`k3s/`](k3s/))

Turns the hardened Raspberry Pi 3B nodes into a memory-tuned K3s cluster using a 3-tier node split designed for 1 GB RAM boards:

- **Control plane (`[k3s_master]`):** Runs a pure headless `k3s server` (`disable-agent: true`, `egress-selector-mode: pod`, `disable-helm-controller: true`, `tls-san` for the master's LAN address, default Traefik/ServiceLB/`metrics-server` disabled, plus `zram` compressed RAM swap tuned with `vm.swappiness=100` and `vm.page-cluster=0`) so no local `kubelet`/`containerd` or pods starve the 1 GB master.
- **Infra / Edge (`[k3s_infra]`):** Dedicated worker node pre-tainted at join time (labeled by `setup-infra.yml`) running **Traefik** (latest stable release, bound directly to ports `80`/`443` via `hostNetwork`) and latest stable **`metrics-server`** (deployed atomically via Kustomize), keeping ingress and metrics off the master and compute nodes.
- **Compute workers (remaining `[k3s_workers]`):** Dedicated to application workloads with workers pinned to the master's exact K3s version and kubelet memory reservation/eviction guardrails (`system-reserved=memory=100Mi`, `kube-reserved=memory=100Mi`, `eviction-hard=memory.available<100Mi,nodefs.available<10%`).

- **Full walkthrough & prerequisites:** [`k3s/README.md`](k3s/README.md)
- **Playbooks** (run from the repository root):
  ```bash
  ansible-playbook k3s/pre-k3s-hardening.yml   # cgroups, vxlan/zram module check (conditional extra-modules fallback), stop Docker/containerd, gpu_mem=16, disk swap off, journald cap, staggered reboots
  ansible-playbook k3s/install-k3s.yml         # lean K3s server + version-pinned workers (serial batches of 3) + fetch 0600 kubeconfig
  ansible-playbook k3s/setup-infra.yml         # label/taint infra node + deploy latest stable Traefik & Kustomized metrics-server from k3s/infra/
  ./pi-cluster/update-k3s.sh                   # interactive per-component version picker & in-place upgrade of K3s, Traefik, metrics-server, & kubectl (checkpoint + --rollback)
  ansible-playbook k3s/uninstall-k3s.yml       # optional full Phase 2 rollback (K3s, zram, k3s/k3s.yaml, & hardening; pass -e undo_hardening=false to keep hardening)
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
   - Adjust `ansible_user` or `ansible_ssh_private_key_file` under `[all:vars]` (or per-host `ansible_host=` / `ansible_user=` entries) if your SSH setup differs.
2. **Optionally tune [`ansible.cfg`](ansible.cfg):**
   - `forks = 10` caps how many hosts Ansible runs in parallel (it is not a hard node limit). With 5 Pis it works out of the box; with 25 Pis it runs in waves of 10 (note that `pre-k3s-hardening.yml` staggers reboots by `index * 60s`, so raising `forks` keeps all nodes on a single 1-minute cadence if your router handles the connections).
3. **Minimum cluster size:**
   - The 3-tier layout (`master` + dedicated `infra` + compute workers) requires at least **3 Pis** (1 master, 1 infra, 1+ compute workers).
   - On a **2-Pi** setup, leave `[k3s_infra]` empty during `install-k3s.yml` (so the single worker isn't tainted `NoSchedule` at join time), and either skip `setup-infra.yml` or remove the `NoSchedule` taint in [`k3s/install-k3s.yml`](k3s/install-k3s.yml) and [`k3s/setup-infra.yml`](k3s/setup-infra.yml) so the single worker runs both infra and app pods.
