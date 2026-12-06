# K3s Setup — Detailed Walkthrough

## Overview
This directory contains three Ansible playbooks and a `infra/` manifests folder:
- `pre-k3s-hardening.yml` — prepares every Pi 3B node before K3s is installed.
- `install-k3s.yml` — installs the lean K3s control plane on one master and agents on the rest.
- `setup-infra.yml` — labels/taints the dedicated infra node and deploys Traefik + `metrics-server` from `infra/`.

Inventory groups come from `../hosts.ini`:
- `[pis]` — all 10 nodes
- `[k3s_master]` — `pi-10.lan` (coolest node: pure headless control plane with `disable-agent: true` + `zram`)
- `[k3s_workers]` — `pi-01.lan`–`pi-09.lan` (all 9 agent nodes)
- `[k3s_infra]` — `pi-09.lan` (2nd coolest node: dedicated infra/edge node for Traefik + `metrics-server`, leaving `pi-01`–`pi-08` for app workloads)

---

## `pre-k3s-hardening.yml`

### Play header
```yaml
- name: Pre-K3s hardening for Pi 3B nodes
  hosts: pis          # runs on all 10 nodes in parallel
  become: true        # use sudo
```

### Task 1 — Ensure memory cgroups are enabled
```yaml
- name: Ensure memory cgroups are enabled
  ansible.builtin.shell: |
    set -e
    if grep -qw 'memory' /sys/fs/cgroup/cgroup.controllers 2>/dev/null; then
      exit 0
    fi
    F=""
    for candidate in /boot/firmware/current/cmdline.txt /boot/firmware/cmdline.txt /boot/cmdline.txt; do
      if [ -f "$candidate" ]; then
        F="$candidate"
        break
      fi
    done
    if [ -z "$F" ]; then
      echo "Error: memory cgroup not enabled and no cmdline.txt found" >&2
      exit 1
    fi
    changed=0
    for tok in cgroup_enable=memory cgroup_memory=1; do
      if ! grep -qE "(^|[[:space:]])${tok}([[:space:]]|$)" "$F"; then
        sed -i "s/$/ ${tok}/" "$F"
        changed=1
      fi
    done
    if [ "$changed" -eq 1 ]; then
      echo "CHANGED"
    fi
  args:
    executable: /bin/bash
  register: cg
  changed_when: "'CHANGED' in cg.stdout"
```
- `hosts: pis` targets all nodes; `become: true` runs as root.
- First checks `/sys/fs/cgroup/cgroup.controllers`: on **Ubuntu 26.04 for Pi**, `memory` is already enabled by default in the kernel, so the task exits cleanly with no file edits and no reboot.
- If `memory` is *not* active (e.g., on older Ubuntu or Raspberry Pi OS images), it auto-detects `cmdline.txt` across `/boot/firmware/current/cmdline.txt` (Ubuntu 26.04 A/B layout), `/boot/firmware/cmdline.txt`, and `/boot/cmdline.txt`, appends any missing tokens (`cgroup_enable=memory` and `cgroup_memory=1`), and prints `CHANGED` so Task 7 triggers a reboot only when needed.

**Why (`cgroup_enable=memory cgroup_memory=1`):**
- Linux **cgroups** (control groups) are how the kernel meters and caps CPU, memory, and I/O per container.
- On many Raspberry Pi kernels (Raspberry Pi OS and older Ubuntu for Pi releases), the **memory cgroup controller** is disabled at boot by default to save a few megabytes of kernel RAM overhead on small boards.
- `cgroup_enable=memory` tells the kernel to activate the memory cgroup subsystem, and `cgroup_memory=1` enables memory accounting/limits within it (both are standard on Raspberry Pi boot configs across cgroup v1/v2 kernels).
- Without memory cgroups enabled, `kubelet` and `containerd` cannot enforce pod `resources.limits.memory`, track per-pod memory usage, isolate OOM kills to a single container, or trigger memory-pressure eviction—and K3s will refuse to start.
- Because kernel command-line parameters in `cmdline.txt` are only read by the bootloader at startup, a **reboot** (Task 7) is required whenever `cmdline.txt` is modified.

### Task 2 — Stop and disable Docker and system containerd
```yaml
- name: Stop and disable Docker and system containerd (K3s bundles its own containerd)
  ansible.builtin.systemd:
    name: "{{ item }}"
    state: stopped
    enabled: false
  loop:
    - docker.service
    - docker.socket
    - containerd.service
  failed_when: false
```
- Stops and disables `docker.service`, `docker.socket`, and the system `containerd.service` (ignoring nodes where they aren't installed).

**Why:** K3s bundles and manages its own `containerd` runtime. Leaving `docker.io` and a second system `containerd` running wastes **~80–150 MB of RAM** on every 1 GB Pi 3B.

### Task 3 — Minimize GPU memory split for headless Pi 3B
```yaml
- name: Minimize GPU memory split for headless Pi 3B
  ansible.builtin.blockinfile:
    path: /boot/firmware/config.txt
    marker: "# {mark} ANSIBLE MANAGED K3S GPU MEM"
    create: false
    block: |
      [all]
      gpu_mem=16
  register: gpu_cfg
```
- Appends an `[all]` + `gpu_mem=16` block to `/boot/firmware/config.txt` (putting `[all]` ensures Pi 3B reads it even if a `[pi4]` or `[pi5]` section appeared earlier in the file).

**Why:** Headless Pi 3B nodes don't need the default 64–76 MB reserved for the VideoCore GPU. Setting `gpu_mem=16` reclaims **~50–60 MB of usable RAM** on every node (applied on reboot).

### Task 4 — Disable swap now
```yaml
- name: Disable swap now
  ansible.builtin.command: swapoff -a
  changed_when: false
  failed_when: false
```
- Runs `swapoff -a` to turn off all active swap devices/files immediately.
- `changed_when: false` → never report as changed.
- `failed_when: false` → don't fail the play if swap was already off.

### Task 5 — Remove swap entries from fstab
```yaml
- name: Remove swap entries from fstab
  ansible.builtin.lineinfile:
    path: /etc/fstab
    regexp: '\sswap\s'
    state: absent
```
- `lineinfile` with `state: absent` deletes any line matching `\sswap\s` (a swap mount entry) so swap stays disabled after reboot.

**Why turn off swap (Tasks 4 & 5):**
- **Kubernetes scheduling & predictability:** Kubernetes assumes a node's memory capacity is real RAM. With swap enabled, pods can quietly spill onto disk instead of hitting their memory limit and failing/evicting cleanly, causing unpredictable latency spikes and breaking kubelet's memory-pressure calculations (kubelet also rejects swap by default unless explicitly configured otherwise).
- **MicroSD performance & lifespan on Pi 3B:** Each Pi 3B has 1GB RAM and boots off a microSD card. Swapping to a uSD card causes severe I/O stalls (thrashing that can make the node miss K3s heartbeats and go `NotReady`) and burns through flash write endurance. It is much better for a runaway container to be OOM-killed quickly than to freeze the node.

### Task 6 — Set swappiness
```yaml
- name: Set swappiness
  ansible.posix.sysctl:
    name: vm.swappiness
    value: "1"
    state: present
    reload: true
```
- Sets `vm.swappiness=1` persistently in sysctl config and applies it immediately via `sysctl --system` (`reload: true`).

**Why set `vm.swappiness=1` if swap is already turned off?**
- **Defense in depth:** When no swap is active, `vm.swappiness` has no swap device to write to—it acts as a safety net in case swap or `zram` is ever re-enabled later (for example, by a package, image, or manual troubleshooting).
- **Why `1` instead of `0`:** `vm.swappiness` controls how aggressively the kernel prefers swapping anonymous memory vs. dropping filesystem page cache (range `0–200`, Ubuntu default `60`). Setting it to `1` tells the kernel to avoid swapping as much as possible and reclaim file cache first, while still allowing emergency swapping if swap is ever present—avoiding subtle OOM/reclaim quirks that `0` can trigger on some Linux kernel versions.

### Task 7 — Reboot if boot config changed (staggered 1 min apart)
```yaml
- name: Reboot nodes to apply boot config changes (staggered 1 min apart)
  ansible.builtin.reboot:
    pre_reboot_delay: "{{ ansible_play_hosts.index(inventory_hostname) * 60 }}"
    reboot_timeout: "{{ ansible_play_hosts.index(inventory_hostname) * 60 + 600 }}"
  when: cg.changed or gpu_cfg.changed
```
- Runs in parallel across all nodes needing a reboot (`forks = 10` in `../ansible.cfg`), staggering each Pi's shutdown by **1 minute** (`+0m`, `+1m`, …, `+9m`).
- `reboot_timeout` is set to `pre_reboot_delay + 600` so every node gets a full **10-minute wait ceiling after its own reboot starts** (because `ansible.builtin.reboot` counts `pre_reboot_delay` toward `reboot_timeout`). It's a max timeout, not a fixed sleep—Ansible finishes each node as soon as its SSH responds.
- `when: cg.changed or gpu_cfg.changed` → skips rebooting nodes already configured.

**Why 1-minute stagger & 10-minute ceiling:**
- **1-minute stagger:** Rebooting all 10 Pis simultaneously sends a burst of DHCP requests that can overwhelm a small router (like the GL.iNet Opal). Spacing reboots 1 minute apart caps router load to 1 Pi per minute while still overlapping the boots in parallel (~14 minutes total wall-clock time instead of ~45+ minutes serially).
- **10-minute ceiling (`reboot_timeout: 600`):** On Pi 3Bs running Ubuntu 26.04, a reboot can occasionally take 4–5+ minutes to finish boot services and answer SSH, which tripped the original 5-minute (`300`s) timeout. Raising the ceiling to 10 minutes prevents false timeouts without slowing down faster-booting nodes.

---

## `install-k3s.yml`

This playbook is structured as **three sequential plays**:
1. **Play 1 (Master)** — installs the K3s control plane on `pi-10.lan` and reads its cluster join token into memory.
2. **Play 2 (Workers)** — installs K3s agents on the other 9 nodes in parallel batches of 3 (`serial: 3`), joining them to the master using that token.
3. **Play 3 (Kubeconfig)** — copies the admin `kubeconfig` to your workstation and rewrites its server address so `kubectl` can talk to the cluster remotely.

### Play 1 — Master install
```yaml
- name: Install K3s server on master
  hosts: k3s_master       # only pi-10.lan
  become: true
```
- **Why `pi-10.lan` as master:** The single K3s master is your cluster's single point of failure and runs a steady 24/7 baseline load. Putting it on the coolest node in the rack (`pi-10.lan`) gives the control plane the most thermal headroom.

#### Tasks 1.1–1.3 — Enable `zram` compressed RAM swap on the control plane
```yaml
- name: Configure zram0 (50% RAM compressed swap) on control plane
  ansible.builtin.copy:
    dest: /etc/systemd/zram-generator.conf
    mode: "0644"
    content: |
      [zram0]
      zram-size = ram / 2
      compression-algorithm = zstd
      swap-priority = 100
```
- Installs `systemd-zram-generator` and activates `dev-zram0.swap` on `pi-10.lan` only.
- **Why:** Unlike disk swap, `zram` compresses cold pages **in RAM** with **zero microSD writes**. Because `pi-10.lan` runs `disable-agent: true` (no `kubelet`), `zram` works with zero Kubernetes conflict and prevents control-plane memory bursts from ever locking up SSH.

#### Tasks 1.4 & 1.5 — Write lean control-plane-only `/etc/rancher/k3s/config.yaml`
```yaml
- name: Write lean control-plane-only K3s server config for 1GB Pi 3B
  ansible.builtin.copy:
    dest: /etc/rancher/k3s/config.yaml
    mode: "0644"
    content: |
      disable-agent: true
      disable:
        - traefik
        - servicelb
        - metrics-server
```
**Why these settings are critical on a 1 GB Pi 3B:**
- **`disable-agent: true`**: By default, `k3s server` also runs a full agent (`kubelet` + `containerd` + Flannel + `kube-proxy`), consuming an extra **~200–300 MB of RAM**. Since `pi-10.lan` never runs pods (all workloads run on `pi-01`–`pi-09`), turning off the local agent turns `pi-10.lan` into a pure headless control plane with plenty of RAM headroom. *(Note: with `disable-agent: true`, `kubectl get nodes` lists the **9 worker nodes** `pi-01`–`pi-09`, not `pi-10`—that's expected.)*
- **`disable: [traefik, servicelb, metrics-server]`**: Prevents K3s from running default Traefik/Helm/metrics-server jobs; `setup-infra.yml` deploys Traefik and `metrics-server` onto `pi-09.lan` instead.

#### Task 1.6 — Install K3s server (and restart if config changed)
```yaml
- name: Install K3s server
  ansible.builtin.shell: |
    set -e
    curl -sfL https://get.k3s.io | sh -
  args:
    executable: /bin/bash
    creates: /usr/local/bin/k3s
  register: k3s_server_install
```
- Downloads and runs the official K3s installer, which sets up and starts `k3s.service` reading `/etc/rancher/k3s/config.yaml`.
- `creates: /usr/local/bin/k3s` skips reinstalling if already present, and a follow-up task restarts `k3s.service` automatically if `config.yaml` changed on an existing install.

**What this installs on the master:** A pure headless Kubernetes control plane (`kube-apiserver`, `kube-controller-manager`, `kube-scheduler`, and embedded SQLite datastore) listening on TCP port `6443`, with no local `kubelet`/`containerd`. CoreDNS and `local-path-provisioner` automatically schedule onto the worker nodes once Play 2 joins them.

#### Task 1.4 — Wait for node-token
```yaml
- name: Wait for node-token
  ansible.builtin.wait_for:
    path: /var/lib/rancher/k3s/server/node-token
    timeout: 120
```
- Blocks until the server finishes bootstrapping and writes its join token file (up to 2 minutes).

**Why:** On a Pi 3B, first-time K3s startup (generating TLS certificates, initializing the datastore, and writing the join token) takes a little time after the installer exits. Waiting avoids a race condition in the next task.

#### Task 1.5 — Let K3s server settle after first boot
```yaml
- name: Let K3s server settle after first boot
  ansible.builtin.pause:
    seconds: 30
  when: k3s_server_install.changed
```
- Waits 30 seconds locally on the control machine after a fresh master install (skipped on re-runs).

**Why:** Gives `pi-10.lan` breathing room after initial K3s startup (combined with `ansible_timeout=60` in `../hosts.ini`) so subsequent `sudo` tasks don't time out under load.

#### Task 1.6 — Read node token
```yaml
- name: Read node token
  ansible.builtin.slurp:
    src: /var/lib/rancher/k3s/server/node-token
  register: node_token_raw
```
- `slurp` reads the root-owned (`0600`) token file over Ansible and base64-encodes it into `node_token_raw.content`.

**Why:** Using `slurp` keeps the join secret in Ansible memory rather than writing a temporary file to disk on your workstation.

#### Task 1.7 — Expose token as fact
```yaml
- name: Expose token as fact
  ansible.builtin.set_fact:
    k3s_token: "{{ node_token_raw.content | b64decode | trim }}"
    k3s_url: "https://{{ inventory_hostname }}:6443"
```
- Decodes the base64 token, strips the trailing newline (`trim`), and stores `k3s_token` as a host fact on `pi-10.lan`.
- `k3s_url` records the API endpoint for reference.

---

### Play 2 — Agent install
```yaml
- name: Install K3s agents on workers
  hosts: k3s_workers
  serial: 3
  become: true
  vars:
    k3s_master_host: "{{ hostvars[groups['k3s_master'][0]]['inventory_hostname'] }}"
    k3s_token: "{{ hostvars[groups['k3s_master'][0]]['k3s_token'] }}"
```
- `serial: 3` installs and joins workers in parallel batches of 3 (3 quick waves total)—fast while keeping concurrent download bandwidth and SQLite registration writes gentle on the Opal router and 1 GB `pi-10.lan` master.
- `hostvars[groups['k3s_master'][0]]` reads variables from the first (and only) host in `[k3s_master]`, pulling both its hostname (`pi-10.lan`) and the `k3s_token` fact captured in Play 1.

**Why:** This dynamically wires the workers to whichever node is listed under `[k3s_master]` in `../hosts.ini`—no hardcoded master hostname or manually copy-pasted tokens.

#### Tasks 2.1 & 2.2 — Write lean agent `/etc/rancher/k3s/config.yaml`
```yaml
- name: Write lean K3s agent config for 1GB Pi 3B
  ansible.builtin.copy:
    dest: /etc/rancher/k3s/config.yaml
    mode: "0644"
    content: |
      kubelet-arg:
        - "system-reserved=memory=150Mi"
        - "kube-reserved=memory=150Mi"
        - "eviction-hard=memory.available<150Mi,nodefs.available<10%"
```
- Reserves 150 MiB for Ubuntu/SSH and 150 MiB for `k3s-agent`, and tells kubelet to evict runaway pods before available RAM drops below 150 MiB so workers don't lock up SSH either.

#### Task 2.3 — Install K3s agent
```yaml
- name: Install K3s agent
  ansible.builtin.shell: |
    set -e
    curl -sfL https://get.k3s.io | K3S_URL="https://{{ k3s_master_host }}:6443" K3S_TOKEN="{{ k3s_token }}" sh -
  args:
    executable: /bin/bash
    creates: /usr/local/bin/k3s
```
- Runs the same installer with `K3S_URL` and `K3S_TOKEN` set, which tells the script to install in **agent (worker) mode** (`k3s-agent.service`) and register with the master over HTTPS port `6443`.
- `creates: /usr/local/bin/k3s` skips workers that are already installed.

**Why agent mode is lightweight:** Workers only run `kubelet`, `containerd`, `kube-proxy`, and Flannel—no API server, scheduler, or datastore—keeping their idle footprint around ~100–150 MB RAM so most of each Pi's 1 GB RAM stays available for pods.

---

### Play 3 — Fetch kubeconfig
```yaml
- name: Fetch kubeconfig to control machine
  hosts: k3s_master
  become: true
```

#### Task 3.1 — Copy kubeconfig
```yaml
- name: Copy kubeconfig to control machine
  ansible.builtin.fetch:
    src: /etc/rancher/k3s/k3s.yaml
    dest: "{{ playbook_dir }}/k3s.yaml"
    flat: true
```
- `fetch` copies `/etc/rancher/k3s/k3s.yaml` from `pi-10.lan` to `k3s/k3s.yaml` on your control machine (`flat: true` avoids creating nested hostname directories, and `playbook_dir` ensures the path is consistent regardless of your working directory).

**Why you keep (don't delete) `k3s.yaml`:** This file is your cluster's admin `kubeconfig`—it contains the API server URL, CA certificate, and admin client certificate/key that `kubectl` needs on **every** command. It is listed in `.gitignore` so credentials aren't accidentally committed.

#### Task 3.2 — Rewrite server URL
```yaml
- name: Rewrite server URL in kubeconfig
  ansible.builtin.replace:
    path: "{{ playbook_dir }}/k3s.yaml"
    regexp: 'https://127\.0\.0\.1:6443'
    replace: "https://{{ inventory_hostname }}:6443"
  delegate_to: localhost
  become: false
```
- Rewrites `https://127.0.0.1:6443` to `https://pi-10.lan:6443` inside the fetched local file.
- `delegate_to: localhost` + `become: false` runs the edit on your workstation without sudo.

**Why:** K3s generates `/etc/rancher/k3s/k3s.yaml` pointing at `127.0.0.1:6443` so local `kubectl` works on the master itself. On your workstation, `127.0.0.1` would point to your laptop instead of `pi-10.lan`, so it must be rewritten to the master's LAN hostname.

---

## `setup-infra.yml` and `infra/`

Keeps cluster infrastructure (Ingress + metrics) off the 1 GB master (`pi-10.lan`) by pinning it to the dedicated infra node (`[k3s_infra]` → `pi-09.lan`, the second coolest Pi), while keeping `pi-01`–`pi-08` purely for application workloads.

### Files in `k3s/infra/`
- **`infra/traefik.yaml`** — Standard Kubernetes manifest for Traefik v3 (`traefik:v3.2`, default `IngressClass: traefik`):
  - Pinned to `node-role.kubernetes.io/infra=true` with matching `NoSchedule` toleration.
  - Uses `hostNetwork: true` (`dnsPolicy: ClusterFirstWithHostNet`, `strategy: Recreate`) to bind directly to ports **80** and **443** on `pi-09.lan`—giving you one clean LAN entry point (`http://pi-09.lan/...`) without needing `servicelb` or MetalLB.
  - Health probe bound to `127.0.0.1:8080/ping` only (not exposed on LAN), with Pi 3B resource limits (`64Mi` request / `192Mi` limit).
- **`infra/metrics-server-patch.yaml`** — Strategic-merge patch applied on top of upstream `metrics-server` (`v0.7.2`) to:
  - Pin it to the `infra` node (`nodeSelector` + `toleration`).
  - Enable `--kubelet-insecure-tls` (required for K3s's self-signed kubelet certs) and `--metric-resolution=30s` (gentler CPU usage on Pi 3Bs).
  - Cap memory at `120Mi`.

### What `setup-infra.yml` does
1. **Play 1 (`hosts: k3s_infra`)**: Gathers the real Kubernetes node name (`ansible_hostname`, e.g., `pi-09`) dynamically from `[k3s_infra]` in `../hosts.ini`.
2. **Play 2 (`hosts: k3s_master`)**:
   - Waits until `pi-09` is registered in K3s.
   - Labels `pi-09` with `node-role.kubernetes.io/infra=true` and taints it `node-role.kubernetes.io/infra=true:NoSchedule` so regular app pods stay on `pi-01`–`pi-08`.
   - Copies `k3s/infra/` to `/tmp/k3s-infra` on `pi-10.lan`, applies `traefik.yaml`, applies upstream `metrics-server` `v0.7.2` + `metrics-server-patch.yaml`, waits for both rollouts to finish, and cleans up `/tmp/k3s-infra`.

---

## Preparing the Base / Connecting Machine

One-time setup on your workstation (e.g., Linux `amd64` laptop) before running the playbooks or connecting with `kubectl`:

### 1. Install Ansible and `ansible.posix`
`pre-k3s-hardening.yml` uses the `ansible.posix.sysctl` module:
```bash
sudo apt update && sudo apt install -y ansible
ansible-galaxy collection list ansible.posix || ansible-galaxy collection install ansible.posix
```

### 2. Install `kubectl`
Download the official stable Linux `kubectl` binary, verify its SHA-256 checksum, and install it to `/usr/local/bin/kubectl` (replace `amd64` with `arm64` if running on an ARM workstation):
```bash
KUBECTL_VERSION="$(curl -L -s https://dl.k8s.io/release/stable.txt)"
curl -LO "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
curl -LO "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check
sudo install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl
rm kubectl kubectl.sha256
kubectl version --client
```

---

## How to run

Run all commands below from the **repository root** (`ansible.cfg` automatically sets `inventory = hosts.ini`, `forks = 10`, and `timeout = 60`, so `-i hosts.ini` is not needed):

### 1. Unlock your SSH key & verify connectivity
Ensure the key referenced in `hosts.ini` (`~/.ssh/id_ed25519`) is loaded in `ssh-agent` and confirm all 10 Pis respond with `pong`:
```bash
ssh-add -l || ssh-add ~/.ssh/id_ed25519
ansible pis -m ping
```

### 2. Run pre-K3s hardening
```bash
ansible-playbook k3s/pre-k3s-hardening.yml
```
All 10 nodes run in parallel; any nodes whose boot config (`cmdline.txt` or `config.txt` for `gpu_mem=16`) changed will stagger their reboots **1 minute apart** (`pre_reboot_delay`) to avoid DHCP bursts on the router, with a 10-minute wait per node after reboot starts. Re-running this playbook later is safe and skips rebooting nodes already configured.

### 3. Install K3s across the cluster
```bash
ansible-playbook k3s/install-k3s.yml
```
This installs the K3s server on `pi-10.lan`, joins `pi-01.lan`–`pi-09.lan` as worker agents in parallel batches of 3 (`serial: 3`), and fetches the rewritten admin kubeconfig to `k3s/k3s.yaml`.

### 4. Deploy Traefik + `metrics-server` on the infra node (`pi-09.lan`)
```bash
ansible-playbook k3s/setup-infra.yml
```
This labels and taints `pi-09` as your dedicated infra/edge node, deploys Traefik bound to ports `80`/`443` on `pi-09.lan`, deploys `metrics-server` pinned to `pi-09`, and waits for both pods to become Ready.

### 5. Verify with `kubectl`
```bash
mkdir -p ~/.kube
mv k3s/k3s.yaml ~/.kube/config
chmod 600 ~/.kube/config
kubectl get nodes
kubectl get pods -A -o wide
kubectl top nodes
```
All 9 worker nodes (`pi-01`–`pi-09`) should show `Ready` (with `pi-09` labeled `infra`; `pi-10` is a pure control-plane server with `disable-agent: true`, so it serves the API without registering as a schedulable node), `traefik` and `metrics-server` should both be `Running` on `pi-09`, and `kubectl top nodes` should report live CPU/RAM usage after ~30–60 seconds.

*(If you prefer not to overwrite `~/.kube/config`, run `chmod 600 k3s/k3s.yaml && export KUBECONFIG=k3s/k3s.yaml` instead.)*

---

## Troubleshooting & Recovery (If `pi-10.lan` Locks Up / Runs Out of Memory)

If `pi-10.lan` ever becomes completely unresponsive to SSH due to a memory spike and `k3s.service` keeps locking it up on boot, you can recover it offline in ~30 seconds without re-flashing the SD card:

1. **Power off `pi-10`** and insert its microSD card into your laptop.
2. **Check the root `ext4` partition** with `lsblk` (typically `/dev/sda2` or `/dev/mmcblk0p2`), run a filesystem check, mount it, and disable `k3s.service` autostart:
   ```bash
   sudo umount /dev/sda* 2>/dev/null || true
   sudo e2fsck -f -y /dev/sda2
   sudo mkdir -p /mnt/pi10
   sudo mount /dev/sda2 /mnt/pi10
   sudo rm -f /mnt/pi10/etc/systemd/system/multi-user.target.wants/k3s.service
   sudo umount /mnt/pi10
   ```
3. **Put the microSD card back into `pi-10` and power it on.** It will boot cleanly to Ubuntu with SSH working (without auto-starting K3s).
4. **Re-apply the lean K3s config and restart `k3s`** from the repository root on your laptop:
   ```bash
   ansible-playbook k3s/install-k3s.yml
   ```
   - Keeping the existing install (instead of running `k3s-uninstall.sh`) preserves `pi-10`'s `node-token` so any workers that already joined reconnect automatically.
   - If you ever *do* want a completely fresh reinstall from scratch, run `sudo /usr/local/bin/k3s-uninstall.sh` on `pi-10.lan` (and `sudo /usr/local/bin/k3s-agent-uninstall.sh` on any already-joined workers) before re-running `install-k3s.yml`.
   - If `kubectl get nodes` shows a leftover stale `pi-10 NotReady` entry from before `disable-agent: true` was enabled, remove it with `kubectl delete node pi-10`.
