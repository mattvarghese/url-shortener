# K3s Setup — Detailed Walkthrough

## Overview
This directory contains four Ansible playbooks and an `infra/` manifests folder:
- `pre-k3s-hardening.yml` — prepares every Pi 3B node before K3s is installed.
- `install-k3s.yml` — installs the lean K3s control plane on one master and version-pinned agents on the rest.
- `setup-infra.yml` — labels/taints the dedicated infra node and deploys the latest stable Traefik + Kustomized `metrics-server` from `infra/`.
- `uninstall-k3s.yml` — idempotent Phase 2 undo playbook that cleanly removes K3s, `zram`, `k3s/k3s.yaml`, and (by default) pre-K3s hardening to roll the cluster back to the end of Phase 1.

Inventory groups come from `../hosts.ini`:
- `[pis]` — all 10 nodes
- `[k3s_master]` — `pi-10.lan` (coolest node: pure headless control plane with `disable-agent: true`, `egress-selector-mode: pod`, `disable-helm-controller: true`, `tls-san`, and `zram`)
- `[k3s_workers]` — `pi-01.lan`–`pi-09.lan` (all 9 agent nodes)
- `[k3s_infra]` — `pi-09.lan` (2nd coolest node: dedicated infra/edge node for Traefik + `metrics-server`, leaving `pi-01`–`pi-08` for app workloads)

---

## `pre-k3s-hardening.yml`

### Play header
```yaml
- name: Pre-K3s hardening for Pi 3B nodes
  hosts: pis          # runs on all nodes in parallel (up to forks in ../ansible.cfg)
  gather_facts: false
  become: true        # use sudo
```

### Task 1 — Ensure memory cgroups are enabled
```yaml
- name: Ensure memory cgroups are enabled
  ansible.builtin.shell: |
    set -euo pipefail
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
        sed -i "1s/$/ ${tok}/" "$F"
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
- If `memory` is *not* active (e.g., on older Ubuntu or Raspberry Pi OS images), it auto-detects `cmdline.txt` across `/boot/firmware/current/cmdline.txt` (Ubuntu 26.04 A/B layout), `/boot/firmware/cmdline.txt`, and `/boot/cmdline.txt`, appends any missing tokens (`cgroup_enable=memory` and `cgroup_memory=1`) strictly to line 1 (`1s/$/ .../`), and prints `CHANGED` so Task 12 triggers a reboot only when needed.

**Why (`cgroup_enable=memory cgroup_memory=1`):**
- Without memory cgroups enabled, `kubelet` and `containerd` cannot enforce pod `resources.limits.memory`, track per-pod memory usage, isolate OOM kills to a single container, or trigger memory-pressure eviction—and K3s will refuse to start.

### Tasks 2–3 — Verify `vxlan` & `zram` kernel modules (conditional fallback for older Ubuntu)
```yaml
- name: Check required kernel modules (vxlan for Flannel, zram for master)
  ansible.builtin.shell: |
    set -euo pipefail
    missing=""
    for mod in vxlan zram; do
      if ! modprobe -n "$mod" >/dev/null 2>&1; then
        missing="${missing:+${missing} }${mod}"
      fi
    done
    if [ -z "$missing" ]; then
      exit 0
    fi
    echo "MISSING:${missing}"
  args:
    executable: /bin/bash
  register: kmod_check
  changed_when: false

- name: Install extra Raspberry Pi kernel modules if vxlan or zram is missing
  ansible.builtin.shell: |
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=120 update -qq
    kver="$(uname -r)"
    pkg=""
    for candidate in "linux-modules-extra-${kver}" "linux-modules-extra-raspi"; do
      cand="$(apt-cache policy "$candidate" 2>/dev/null | awk '/Candidate:/ {print $2}')"
      if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
        pkg="$candidate"
        break
      fi
    done
    if [ -z "$pkg" ]; then
      echo "Error: missing kernel module(s) (${missing_mods}) for ${kver} and no linux-modules-extra package is available." >&2
      exit 1
    fi
    apt-get install -y -o DPkg::Lock::Timeout=120 "$pkg"
    echo "CHANGED:${pkg}"
  args:
    executable: /bin/bash
  environment:
    missing_mods: "{{ kmod_check.stdout | replace('MISSING:', '') | trim }}"
  when: "'MISSING:' in kmod_check.stdout"
  register: extra_modules
  changed_when: "'CHANGED:' in (extra_modules.stdout | default(''))"
```
- Probes `modprobe -n vxlan` and `modprobe -n zram` first.
- On **Ubuntu 26.04 (`resolute`)**, Canonical removed `linux-modules-extra-raspi` and bundled `vxlan`/`zram` directly into the main `linux-modules-raspi` package, so Task 2 succeeds and Task 3 is skipped cleanly (zero apt changes, zero unnecessary reboots).
- On older Ubuntu releases (e.g., 22.04) where either module is missing, Task 3 automatically locates and installs whichever of `linux-modules-extra-$(uname -r)` or `linux-modules-extra-raspi` has a real apt candidate (and fails loudly with `uname -r` if neither exists).

### Task 4 — Stop and disable Docker and system containerd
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

### Task 5 — Minimize GPU memory split for headless Pi 3B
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

### Task 6 — Disable non-zram swap devices now
```yaml
- name: Disable non-zram swap devices now (preserves master zram0 on re-runs)
  ansible.builtin.shell: |
    set -euo pipefail
    changed=0
    while IFS= read -r dev; do
      [[ -z "$dev" || "$dev" == /dev/zram* ]] && continue
      swapoff "$dev"
      changed=1
    done < <(swapon --show=NAME --noheadings 2>/dev/null || true)
    if [ "$changed" -eq 1 ]; then
      echo "CHANGED"
    fi
  args:
    executable: /bin/bash
  register: swapoff_res
  changed_when: "'CHANGED' in swapoff_res.stdout"
```
- Disables any active disk/file swap immediately while skipping `/dev/zram*` so re-running `pre-k3s-hardening.yml` after `install-k3s.yml` never kills the live `zram0` swap on `pi-10.lan`.

### Task 7 — Remove disk swap entries from `/etc/fstab`
```yaml
- name: Remove disk swap entries from fstab
  ansible.builtin.lineinfile:
    path: /etc/fstab
    regexp: '\sswap\s'
    state: absent
```
- Deletes any persistent disk swap mount entries so microSD swap stays disabled after reboot.

**Why turn off disk swap (Tasks 6 & 7):**
- **Kubernetes scheduling & predictability:** Worker `kubelet` nodes assume node memory capacity is real RAM; disk swap causes latency spikes and breaks memory-pressure eviction.
- **MicroSD performance & lifespan on Pi 3B:** Swapping to a uSD card causes severe I/O stalls (thrashing that makes nodes miss K3s heartbeats and go `NotReady`) and burns through flash write endurance.

### Task 8 — Set low swappiness on worker nodes
```yaml
- name: Set low swappiness on worker nodes (master tunes swappiness for zram)
  ansible.posix.sysctl:
    name: vm.swappiness
    value: "1"
    sysctl_file: /etc/sysctl.d/99-k3s-pi.conf
    state: present
    reload: true
  when: inventory_hostname not in groups.get('k3s_master', [])
```
- Sets `vm.swappiness=1` persistently in `/etc/sysctl.d/99-k3s-pi.conf` (required on Ubuntu 26.04, where `systemd-sysctl` ignores `/etc/sysctl.conf`) on worker nodes as defense in depth in case swap is ever enabled temporarily. Skips `[k3s_master]` so it never overwrites the control plane's `zram` sysctl tuning (`vm.swappiness=100`, `vm.page-cluster=0`) set by `install-k3s.yml`.

### Tasks 9–11 — Cap `systemd-journald` disk usage to reduce microSD write wear
```yaml
- name: Ensure systemd-journald drop-in directory exists
  ansible.builtin.file:
    path: /etc/systemd/journald.conf.d
    state: directory
    mode: "0755"

- name: Cap systemd-journald log size to reduce microSD write wear
  ansible.builtin.copy:
    dest: /etc/systemd/journald.conf.d/k3s-pi.conf
    mode: "0644"
    content: |
      [Journal]
      SystemMaxUse=64M
      RuntimeMaxUse=32M
  register: journald_cfg

- name: Restart systemd-journald when log cap changes
  ansible.builtin.systemd:
    name: systemd-journald
    state: restarted
  when: journald_cfg.changed
```
- Caps persistent journald logs on microSD to `64M` and volatile runtime logs in RAM to `32M`, protecting both 1 GB RAM and microSD endurance against chatty Kubernetes/kubelet logs.

### Task 12 — Reboot if boot or kernel module config changed (staggered 1 min apart)
```yaml
- name: Reboot nodes to apply boot or kernel module changes (staggered 1 min apart)
  ansible.builtin.reboot:
    pre_reboot_delay: "{{ ansible_play_hosts.index(inventory_hostname) * 60 }}"
    reboot_timeout: "{{ ansible_play_hosts.index(inventory_hostname) * 60 + 600 }}"
  when: cg.changed or extra_modules.changed or gpu_cfg.changed
```
- Runs in parallel across all nodes needing a reboot (`forks = 10` in `../ansible.cfg`), staggering each Pi's shutdown by **1 minute** (`+0m`, `+1m`, …, `+9m`).
- `reboot_timeout` is set to `pre_reboot_delay + 600` so every node gets a full **10-minute wait ceiling after its own reboot starts** (because `ansible.builtin.reboot` counts `pre_reboot_delay` toward `reboot_timeout`). It's a max timeout, not a fixed sleep—Ansible finishes each node as soon as its SSH responds.
- `when: cg.changed or extra_modules.changed or gpu_cfg.changed` → skips rebooting nodes already configured.

**Why 1-minute stagger & 10-minute ceiling:**
- **1-minute stagger:** Rebooting all 10 Pis simultaneously sends a burst of DHCP requests that can overwhelm a small router (like the GL.iNet Opal). Spacing reboots 1 minute apart caps router load to 1 Pi per minute while still overlapping the boots in parallel (~14 minutes total wall-clock time instead of ~45+ minutes serially). On clusters larger than `forks` (e.g., 25 Pis with `forks = 10`), additional nodes run in subsequent waves without overlapping delays, or you can raise `forks` in `../ansible.cfg`.
- **10-minute ceiling (`600`s):** On Pi 3Bs running Ubuntu 26.04, a reboot can occasionally take 4–5+ minutes to finish boot services and answer SSH; a 10-minute ceiling prevents false timeouts without slowing down faster-booting nodes.

---

## `install-k3s.yml`

This playbook is structured as **three sequential plays**:
1. **Play 1 (Master)** — configures `zram` on `pi-10.lan`, installs the headless K3s control plane, waits for `/readyz`, detects the master's exact K3s version, and reads the join token into Ansible memory (`no_log: true`).
2. **Play 2 (Workers)** — installs K3s agents on the remaining nodes in parallel batches of 3 (`serial: 3`), pinned to the master's exact K3s version and pre-tainting `[k3s_infra]` at join time (labeled by `setup-infra.yml`).
3. **Play 3 (Kubeconfig)** — fetches the admin `kubeconfig` to `k3s/k3s.yaml`, restricts permissions to `0600`, and rewrites its server address to the master's LAN endpoint.

### Play 1 — Master install
```yaml
- name: Install K3s server on master
  hosts: k3s_master       # only pi-10.lan
  gather_facts: false
  become: true
  vars:
    k3s_channel: "stable"
    k3s_version: ""
    k3s_master_addr: "{{ ansible_host | default(inventory_hostname) }}"
```
- **Why `pi-10.lan` as master:** The single K3s master is your cluster's single point of failure and runs a steady 24/7 baseline load. Putting it on the coolest node in the rack (`pi-10.lan`) gives the control plane the most thermal headroom.
- You can optionally pin a specific K3s release on fresh installs with `-e k3s_version=<version>` (or `-e k3s_channel=<channel>`); otherwise Play 1 installs from the `stable` channel and automatically pins all workers in Play 2 to the exact version running on the master.

#### Tasks 1.1–1.5 — Enable & tune `zram` compressed RAM swap on the control plane
```yaml
- name: Install systemd-zram-generator for compressed in-RAM swap (zero uSD writes)
  ansible.builtin.apt:
    name: systemd-zram-generator
    state: present
    update_cache: true
    cache_valid_time: 3600
    lock_timeout: 120

- name: Configure zram0 (100% RAM compressed swap) on control plane
  ansible.builtin.copy:
    dest: /etc/systemd/zram-generator.conf
    mode: "0644"
    content: |
      [zram0]
      zram-size = ram
      compression-algorithm = zstd
      swap-priority = 100
  register: zram_cfg

- name: Tune kernel sysctls for zram compressed swap on control plane
  ansible.posix.sysctl:
    name: "{{ item.name }}"
    value: "{{ item.value }}"
    sysctl_file: /etc/sysctl.d/99-k3s-pi.conf
    state: present
    reload: true
  loop:
    - { name: "vm.swappiness", value: "100" }
    - { name: "vm.page-cluster", value: "0" }

- name: Ensure zram kernel module is loaded before activating swap
  ansible.builtin.shell: |
    set -euo pipefail
    if [ ! -d /sys/module/zram ]; then
      modprobe zram
      udevadm settle
      echo "CHANGED"
    fi
  args:
    executable: /bin/bash
  register: zram_mod
  changed_when: "'CHANGED' in zram_mod.stdout"

- name: Reload systemd and activate zram0 swap on control plane
  ansible.builtin.systemd:
    name: dev-zram0.swap
    state: "{{ 'restarted' if zram_cfg.changed else 'started' }}"
    daemon_reload: true
```
- **Why:** Unlike disk swap, `zram` compresses cold pages **in RAM** (`zstd`) with **zero microSD writes**. Because `pi-10.lan` runs `disable-agent: true` (no `kubelet`), `zram` works with zero Kubernetes conflict and prevents control-plane memory bursts from ever locking up SSH. Setting `zram-size = ram` (~943 MiB virtual swap; with live `zstd` achieving ~5–6.7× compression on K3s memory, even a full `zram0` uses only ~140–190 MiB physical RAM) eliminates brief OOM kills during `k3s` restarts and Go GC spikes. Setting `vm.swappiness=100` lets Linux proactively compress idle anonymous pages into zram before memory pressure spikes, and `vm.page-cluster=0` disables swap read-ahead (unnecessary for random-access RAM-backed zram). Explicitly loading `modprobe zram && udevadm settle` before starting `dev-zram0.swap` prevents a 90-second systemd device timeout on a live Pi that has not rebooted yet, and restarting `dev-zram0.swap` when `zram_cfg.changed` ensures config edits apply immediately.

#### Tasks 1.6–1.7 — Write lean control-plane-only `/etc/rancher/k3s/config.yaml`
```yaml
- name: Ensure /etc/rancher/k3s directory exists
  ansible.builtin.file:
    path: /etc/rancher/k3s
    state: directory
    mode: "0755"

- name: Write lean control-plane-only K3s server config for 1GB Pi 3B
  ansible.builtin.copy:
    dest: /etc/rancher/k3s/config.yaml
    mode: "0644"
    content: |
      disable-agent: true
      egress-selector-mode: pod
      disable-helm-controller: true
      tls-san:
      {% for san in ([k3s_master_addr, inventory_hostname] | unique) %}
        - "{{ san }}"
      {% endfor %}
      disable:
        - traefik
        - servicelb
        - metrics-server
  register: master_cfg
```
**Why these settings are critical on a 1 GB Pi 3B:**
- **`disable-agent: true`**: By default, `k3s server` also runs a full agent (`kubelet` + `containerd` + Flannel + `kube-proxy`), consuming an extra **~200–300 MB of RAM**. Since `pi-10.lan` never runs pods, turning off the local agent turns `pi-10.lan` into a pure headless control plane with plenty of RAM headroom. *(With `disable-agent: true`, `kubectl get nodes` lists the **9 worker nodes** `pi-01`–`pi-09`, not `pi-10`—that's expected.)*
- **`egress-selector-mode: pod`**: Required whenever `disable-agent: true` is used so `kube-apiserver` can tunnel egress traffic over worker agent tunnels to pod IPs/Services (such as `metrics-server` for `kubectl top` and admission webhooks). Without it, `kubectl top` fails with `ServiceUnavailable` / timeout.
- **`disable-helm-controller: true`**: Since all bundled Helm addons are disabled, turning off K3s's built-in Helm controller saves another **~30–50 MB RAM** on the 1 GB master.
- **`tls-san`**: Bakes the master's LAN endpoint (e.g., `pi-10.lan`, plus `ansible_host` if different) into the API server TLS certificate so remote `kubectl` and workers verify TLS cleanly without `x509` SAN errors. *(Note: if adding `tls-san` to an already-installed cluster, clear the cached serving cert on the master before restarting K3s: `sudo k3s kubectl -n kube-system delete secret k3s-serving && sudo rm -f /var/lib/rancher/k3s/server/tls/dynamic-cert.json && sudo systemctl restart k3s`.)*
- **`disable: [traefik, servicelb, metrics-server]`**: Prevents K3s from deploying bundled addons; `setup-infra.yml` deploys Traefik and `metrics-server` onto `pi-09.lan` instead.

#### Tasks 1.8–1.10 — Install K3s server, restart on config change, and ensure running
```yaml
- name: ">> curl -sfL https://get.k3s.io | sh - (install K3s server)"
  ansible.builtin.shell: |
    set -euo pipefail
    curl -sfL https://get.k3s.io | sh -
  args:
    executable: /bin/bash
    creates: /etc/systemd/system/k3s.service
  environment: "{{ ({'INSTALL_K3S_VERSION': k3s_version} if (k3s_version | length > 0) else {'INSTALL_K3S_CHANNEL': k3s_channel}) | combine({'INSTALL_K3S_SKIP_START': 'true'}) }}"
  register: k3s_server_install

- name: Restart K3s server if config changed on existing install
  ansible.builtin.systemd:
    name: k3s
    state: restarted
    enabled: true
    daemon_reload: true
  when: master_cfg.changed and not k3s_server_install.changed

- name: Ensure K3s server service is enabled and running
  ansible.builtin.systemd:
    name: k3s
    state: started
    enabled: true
    daemon_reload: true
  register: server_start
  retries: 3
  delay: 15
  until: server_start is succeeded
```
- `creates: /etc/systemd/system/k3s.service` makes the installer idempotent (and distinct from `k3s-agent.service`).
- **What this installs on the master:** A pure headless Kubernetes control plane (`kube-apiserver`, `kube-controller-manager`, `kube-scheduler`, and embedded SQLite datastore) listening on TCP port `6443`, with no local `kubelet`/`containerd`. CoreDNS and `local-path-provisioner` automatically schedule onto the compute worker nodes once Play 2 joins them.

#### Tasks 1.11–1.12 — Wait for `node-token` and `/readyz`
```yaml
- name: Wait for node-token
  ansible.builtin.wait_for:
    path: /var/lib/rancher/k3s/server/node-token
    timeout: 120

- name: Wait for K3s API server to report ready
  ansible.builtin.command: k3s kubectl get --raw=/readyz
  register: api_ready
  retries: 48
  delay: 5
  until: api_ready.rc == 0 and (api_ready.stdout | trim) == 'ok'
  changed_when: false
```
- Waits until `node-token` exists and `kube-apiserver`'s `/readyz` endpoint returns `ok` (polling every 5s for up to 240s instead of a fixed sleep, exiting immediately on first `ok`).

#### Tasks 1.13–1.16 — Detect exact master K3s version and read join token securely
```yaml
- name: Detect installed K3s version on master
  ansible.builtin.command: k3s --version
  register: k3s_ver_cmd
  changed_when: false

- name: Record master K3s version and endpoint facts
  ansible.builtin.set_fact:
    k3s_installed_version: "{{ k3s_ver_cmd.stdout_lines[0].split()[2] }}"
    k3s_master_endpoint: "{{ k3s_master_addr }}"

- name: Read node token
  ansible.builtin.slurp:
    src: /var/lib/rancher/k3s/server/node-token
  register: node_token_raw
  no_log: true

- name: Expose token as fact
  ansible.builtin.set_fact:
    k3s_token: "{{ node_token_raw.content | b64decode | trim }}"
  no_log: true
```
- Captures the master's exact K3s release (`v1.X.Y+k3sN`) so every worker—including nodes added months later—installs the exact matching version with zero Kubernetes version skew.
- `slurp` + `set_fact` both set `no_log: true` so the join secret is never written to disk on your workstation or printed in Ansible logs.

---

### Play 2 — Agent install
```yaml
- name: Install K3s agents on workers
  hosts: k3s_workers
  serial: 3
  gather_facts: false
  become: true
  vars:
    k3s_master_addr: "{{ hostvars[groups['k3s_master'][0]]['k3s_master_endpoint'] }}"
    k3s_installed_version: "{{ hostvars[groups['k3s_master'][0]]['k3s_installed_version'] }}"
    k3s_token: "{{ hostvars[groups['k3s_master'][0]]['k3s_token'] }}"
    is_infra_node: "{{ inventory_hostname in groups.get('k3s_infra', []) }}"
```
- `serial: 3` installs and joins workers in parallel batches of 3—fast while keeping concurrent downloads and SQLite writes gentle on the Opal router and 1 GB master.
- Dynamically reads the master's endpoint (`ansible_host | default(inventory_hostname)`), exact K3s version, and join token from Play 1.

#### Tasks 2.1–2.2 — Write lean agent `/etc/rancher/k3s/config.yaml`
```yaml
- name: Ensure /etc/rancher/k3s directory exists
  ansible.builtin.file:
    path: /etc/rancher/k3s
    state: directory
    mode: "0755"

- name: Write lean K3s agent config for 1GB Pi 3B
  ansible.builtin.copy:
    dest: /etc/rancher/k3s/config.yaml
    mode: "0644"
    content: |
      kubelet-arg:
        - "system-reserved=memory=100Mi"
        - "kube-reserved=memory=100Mi"
        - "eviction-hard=memory.available<100Mi,nodefs.available<10%"
      {% if is_infra_node | bool %}
      node-taint:
        - "node-role.kubernetes.io/infra=true:NoSchedule"
      {% endif %}
  register: agent_cfg
```
- **Memory math on 943 MiB Pi 3B:** `system-reserved=100Mi` + `kube-reserved=100Mi` + `eviction-hard=100Mi` leaves `~643 MiB` `Allocatable` RAM per worker and gives `pi-09` comfortable headroom to run Traefik (`192Mi` limit) + `metrics-server` (`120Mi` limit) without triggering false `MemoryPressure` evictions, while still evicting runaway pods before kernel OOM locks up SSH.
- **Pre-tainting `[k3s_infra]`:** Applying `node-taint` at join time prevents `coredns` and `local-path-provisioner` from racing onto `pi-09` before `setup-infra.yml` runs. *(Kubernetes kubelet forbids self-assigning `node-role.kubernetes.io/*` labels via `--node-labels`, so `setup-infra.yml` applies the `node-role.kubernetes.io/infra=true` label from the control plane.)*

#### Tasks 2.3–2.5 — Install K3s agent, restart on config change, and ensure running
```yaml
- name: ">> curl -sfL https://get.k3s.io | sh - (install K3s agent pinned to {{ k3s_installed_version }})"
  ansible.builtin.shell: |
    set -euo pipefail
    curl -sfL https://get.k3s.io | sh -
  args:
    executable: /bin/bash
    creates: /etc/systemd/system/k3s-agent.service
  environment:
    INSTALL_K3S_VERSION: "{{ k3s_installed_version }}"
    INSTALL_K3S_SKIP_START: "true"
    K3S_URL: "https://{{ k3s_master_addr }}:6443"
    K3S_TOKEN: "{{ k3s_token }}"
  no_log: true
  register: k3s_agent_install

- name: Restart K3s agent if config changed on existing install
  ansible.builtin.systemd:
    name: k3s-agent
    state: restarted
    enabled: true
    daemon_reload: true
  when: agent_cfg.changed and not k3s_agent_install.changed

- name: Ensure K3s agent service is enabled and running
  ansible.builtin.systemd:
    name: k3s-agent
    state: started
    enabled: true
    daemon_reload: true
  register: agent_start
  retries: 3
  delay: 15
  until: agent_start is succeeded
```
- Passes `K3S_URL`, `K3S_TOKEN`, and `INSTALL_K3S_VERSION` via `environment:` (with `no_log: true`) so the cluster join token never appears in `/proc/<pid>/cmdline` (`ps aux`) or Ansible output.
- Restarts `k3s-agent` automatically if `/etc/rancher/k3s/config.yaml` changes on an existing worker.

---

### Play 3 — Fetch kubeconfig
```yaml
- name: Fetch kubeconfig to control machine
  hosts: k3s_master
  gather_facts: false
  become: true
  vars:
    k3s_master_addr: "{{ hostvars[inventory_hostname]['ansible_host'] | default(inventory_hostname) }}"
  tasks:
    - name: Copy kubeconfig to control machine
      ansible.builtin.fetch:
        src: /etc/rancher/k3s/k3s.yaml
        dest: "{{ playbook_dir }}/k3s.yaml"
        flat: true

    - name: Restrict local kubeconfig permissions to owner-only (0600)
      ansible.builtin.file:
        path: "{{ playbook_dir }}/k3s.yaml"
        mode: "0600"
      delegate_to: localhost
      become: false

    - name: Rewrite server URL in kubeconfig
      ansible.builtin.replace:
        path: "{{ playbook_dir }}/k3s.yaml"
        regexp: 'https://127\.0\.0\.1:6443'
        replace: "https://{{ k3s_master_addr }}:6443"
        mode: "0600"
      delegate_to: localhost
      become: false
```
- Fetches `/etc/rancher/k3s/k3s.yaml` to `k3s/k3s.yaml` (ignored by `.gitignore`), immediately locks down permissions to `0600` (owner read/write only, preventing `kubectl`/Helm permission warnings), and rewrites `127.0.0.1:6443` to the master's LAN endpoint (`k3s_master_addr`, looked up via `hostvars[inventory_hostname]` so `delegate_to: localhost` cannot shadow `ansible_host` with `localhost`).

---

## `setup-infra.yml` and `infra/`

Keeps cluster infrastructure (Ingress + metrics) off the 1 GB master (`pi-10.lan`) by pinning it to the dedicated infra node (`[k3s_infra]` → `pi-09.lan`, the second coolest Pi), while keeping `pi-01`–`pi-08` purely for application workloads.

### Files in `k3s/infra/`
- **`infra/traefik.yaml`** — Version-agnostic Kubernetes manifest for **Traefik** (`docker.io/library/traefik:latest`, default `IngressClass: traefik`):
  - Pinned to `node-role.kubernetes.io/infra=true` with matching `NoSchedule` toleration.
  - Uses `hostNetwork: true` (`dnsPolicy: ClusterFirstWithHostNet`, `strategy: Recreate`) to bind directly to ports **80** and **443** on `pi-09.lan`—giving you one clean LAN entry point (`http://pi-09.lan/...`) without needing `servicelb` or MetalLB.
  - Omits `--providers.kubernetesingress.ingressclass` so `ingressclass.kubernetes.io/is-default-class: "true"` handles both explicit `ingressClassName: traefik` and unclassed `Ingress` objects.
  - Hardened container security context (`allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true` with an `emptyDir` mounted at `/tmp`, `drop: ["ALL"]`, `add: ["NET_BIND_SERVICE"]`) and least-privilege RBAC (`discovery.k8s.io/endpointslices`, no legacy `endpoints`).
  - Health probe bound to `127.0.0.1:8080/ping` only (not exposed on LAN), with Pi 3B resource limits (`64Mi` request / `192Mi` limit).
- **`infra/metrics-server/kustomization.yaml`** + **`infra/metrics-server/metrics-server-patch.yaml`** — Version-agnostic Kustomize overlay applied atomically on top of upstream `metrics-server` `components.yaml` to:
  - Pin it to the `infra` node (`nodeSelector` + `toleration`) on first apply—never scheduling an unpatched pod onto compute workers and never flapping on re-runs.
  - Enable `--kubelet-insecure-tls` (required for K3s's self-signed kubelet certs) and `--metric-resolution=30s` (gentler CPU usage on Pi 3Bs).
  - Cap memory at `120Mi`.

### What `setup-infra.yml` does
1. **Play 1 (`hosts: k3s_infra`, `gather_facts: true`)**: Gathers the real Kubernetes node name (`ansible_facts['hostname'] | lower`, e.g., `pi-09`) dynamically from `[k3s_infra]` in `../hosts.ini`.
2. **Play 2 (`hosts: k3s_master`, `gather_facts: false`)**:
   - Waits up to 180s (`retries: 18`, `delay: 10`) until `pi-09` is registered in K3s.
   - Idempotently ensures `pi-09` has label `node-role.kubernetes.io/infra=true` and taint `node-role.kubernetes.io/infra=true:NoSchedule` (`--overwrite`).
   - Resolves exact stable Traefik (`vX.Y.Z`) and `metrics-server` (`vX.Y.Z`) versions dynamically:
     - On a **fresh cluster** (or if the live Deployment uses a floating tag like `latest`), resolves the latest stable upstream release via GitHub `HEAD` redirect (with Atom XML fallback, zero `api.github.com`).
     - On **re-runs** where the Deployment is already pinned to an exact `vX.Y.Z` tag, preserves the live version (100% idempotent, offline-safe, zero accidental `Recreate` ingress blips—use `./pi-cluster/update-k3s.sh` for intentional upgrades).
     - Supports explicit overrides via `-e traefik_version=<tag>` and `-e metrics_server_version=<tag>`.
   - Copies `k3s/infra/` to `/tmp/k3s-infra` on `pi-10.lan`, pins the resolved Traefik `vX.Y.Z` tag into the **staged** `/tmp/k3s-infra/traefik.yaml` (never modifying tracked repo files), downloads upstream `metrics-server` `components.yaml` for the resolved version into `/tmp/k3s-infra/metrics-server/components.yaml`, applies `traefik.yaml` (`kubectl apply -f`), applies Kustomized `metrics-server` (`kubectl apply -k`), waits up to `420s` per Deployment for cold Pi 3B uSD image pulls and rollouts to finish, and always cleans up `/tmp/k3s-infra` (via `block`/`always`).

---

## `uninstall-k3s.yml` (Phase 2 Undo / Clean Reset)

Cleanly and idempotently rolls back **Phase 2 (`k3s/`)** to the end of **Phase 1 (`pi-cluster/`)**, whether you want to decommission K3s or start a completely fresh end-to-end Phase 2 reinstall. Safe to run on a running cluster, a partially installed cluster, or already-clean nodes.

### What `uninstall-k3s.yml` does (5 sequential plays)
1. **Play 1 (`hosts: all`, `connection: local`, `any_errors_fatal: true`) — Fail-closed safety confirmation:**
   - Prompts once locally (`run_once: true`) to type `yes` before destroying the cluster (or skip interactively with `-e confirm_uninstall=true`), then asserts confirmation across all target hosts (and Plays 2–5 also fail-closed via `meta: end_play` if unconfirmed) so aborting or running with `--limit` never touches a single Pi.
2. **Play 2 (`hosts: k3s_workers`) — Uninstall K3s agents first:**
   - Runs `/usr/local/bin/k3s-agent-uninstall.sh` if present and cleans up any leftover K3s, node-auth, and CNI directories (`/etc/rancher/k3s`, `/etc/rancher/node`, `/var/lib/rancher/k3s`, `/var/lib/kubelet`, `/etc/cni/net.d`, `/var/lib/cni`, `/run/flannel`).
3. **Play 3 (`hosts: k3s_master`) — Uninstall K3s server, then remove `zram`:**
   - Runs `/usr/local/bin/k3s-uninstall.sh` if present **before** stopping `zram0` (so freeing K3s's RAM prevents an OOM spike on the 1 GB master when swap is turned off), then cleans up `/etc/rancher/k3s`, `/etc/rancher/node`, `/var/lib/rancher/k3s`, `/var/lib/kubelet`, and `/tmp/k3s-infra`.
   - Stops `dev-zram0.swap` / `systemd-zram-setup@zram0.service`, runs `swapoff /dev/zram0` + `zramctl --reset /dev/zram0` + `modprobe -r zram` if active, removes `/etc/systemd/zram-generator.conf`, purges `systemd-zram-generator` (`lock_timeout: 120`), reloads systemd, removes `/etc/sysctl.d/99-k3s-pi.conf` (plus any legacy `vm.swappiness` & `vm.page-cluster` entries in `/etc/sysctl.conf`), and resets their live kernel values to Ubuntu defaults (`60` and `3`).
4. **Play 4 (`hosts: localhost`) — Remove repo-local fetched kubeconfig:**
   - Deletes `k3s/k3s.yaml` ONLY.
   - **Important:** This playbook intentionally **never** modifies or deletes `~/.kube/config` (in case you manage other Kubernetes clusters there). If you previously ran `mv k3s/k3s.yaml ~/.kube/config`, remove it manually on your workstation after uninstalling:
     ```bash
     rm -f ~/.kube/config
     ```
5. **Play 5 (`hosts: pis`, controlled by `undo_hardening: true`) — Roll back pre-K3s hardening & staggered reboot:**
   - When `undo_hardening=true` (default): removes the `# BEGIN/END ANSIBLE MANAGED K3S GPU MEM` block from `/boot/firmware/config.txt`, deletes `/etc/systemd/journald.conf.d/k3s-pi.conf` (restarting `systemd-journald` if changed), removes `/etc/sysctl.d/99-k3s-pi.conf` (plus any legacy `vm.swappiness` entry in `/etc/sysctl.conf`) and resets live `vm.swappiness=60`, and re-enables/starts `containerd.service`, `docker.socket`, and `docker.service` (only for units that are installed).
   - Runs a staggered 1-minute reboot (`pre_reboot_delay: index * 60`, `reboot_timeout: index * 60 + 600`) **only** on nodes where `gpu_mem=16` was removed or K3s was uninstalled (note: nodes where K3s was uninstalled still reboot even with `-e undo_hardening=false` to clear residual kernel networking state, while repeat idempotent runs trigger zero reboots).

### What is intentionally preserved
- **All of Phase 1 (`pi-cluster/`):** SSH keys, `ubuntu` passwordless sudo, hostnames, `/usr/local/bin/myupdate.sh`, snap purge, and base packages (`btop`, `iotop`, `lm-sensors`, `docker.io`, etc.).
- **`cmdline.txt` cgroup tokens & `linux-modules-extra-*`:** On Ubuntu 26.04, `pre-k3s-hardening.yml` does not modify `cmdline.txt` or install `linux-modules-extra-*`; on older OSes, leaving them intact avoids needless boot/driver risk.
- **No disk swap in `/etc/fstab`:** Ubuntu Server for Pi ships with no disk swap in `/etc/fstab` by default, and keeping disk swap off protects microSD card endurance.
- **`~/.kube/config`:** Left untouched—remove manually if you moved `k3s/k3s.yaml` there.

### How to run `uninstall-k3s.yml`
From the repository root:
```bash
# Full Phase 2 rollback (interactive 'yes' confirmation, undoes K3s + zram + pre-K3s hardening)
ansible-playbook k3s/uninstall-k3s.yml

# Keep pre-K3s hardening in place (e.g., if you plan to re-run k3s/install-k3s.yml right away)
ansible-playbook k3s/uninstall-k3s.yml -e undo_hardening=false

# Non-interactive confirmation (e.g., scripted reset)
ansible-playbook k3s/uninstall-k3s.yml -e confirm_uninstall=true

# Clean up local kubeconfig if you moved k3s/k3s.yaml to ~/.kube/config (not removed automatically)
rm -f ~/.kube/config

# Verify all nodes returned cleanly to Phase 1 defaults (K3S: none, 894M RAM,
# DOCKER=active, SWAPPINESS=60, PAGE-CLUST=3, SWAP_DEVS=0, GPU_MEM16=no, JOURNALD_CAP=no)
./pi-cluster/status.sh
```

---

## Preparing the Base / Connecting Machine

One-time setup on your workstation (e.g., Linux `amd64` laptop) before running the playbooks or connecting with `kubectl`:

### 1. Install Ansible and `ansible.posix`
`pre-k3s-hardening.yml`, `install-k3s.yml`, and `uninstall-k3s.yml` use the `ansible.posix.sysctl` module:
```bash
sudo apt update && sudo apt install -y ansible
ansible-galaxy collection install ansible.posix
```

### 2. Install `kubectl`
Download the official stable Linux `kubectl` binary, verify its SHA-256 checksum, and install it to `/usr/local/bin/kubectl` (replace `amd64` with `arm64` if running on an ARM workstation). To cherry-pick a specific version (or match a specific Kubernetes minor `stable-1.<minor>.txt`), set `KUBECTL_VERSION` explicitly before running the download commands:
```bash
# Latest stable (or match your cluster minor with stable-1.<minor>.txt, or set KUBECTL_VERSION=<version>)
KUBECTL_VERSION="${KUBECTL_VERSION:-$(curl -L -s https://dl.k8s.io/release/stable.txt)}"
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
All nodes run in parallel (up to `forks`); any nodes whose boot config (`cmdline.txt`, `config.txt` for `gpu_mem=16`) or fallback extra kernel modules changed will stagger their reboots **1 minute apart** (`pre_reboot_delay`) to avoid DHCP bursts on the router, with a 10-minute wait per node after reboot starts. Re-running this playbook later is safe—it skips rebooting already-configured nodes and preserves `zram0` on `[k3s_master]`.

### 3. Install K3s across the cluster
```bash
ansible-playbook k3s/install-k3s.yml
```
This configures `zram` and installs the headless K3s server on `pi-10.lan`, joins `pi-01.lan`–`pi-09.lan` as version-pinned worker agents in parallel batches of 3 (`serial: 3`), and fetches the `0600` rewritten admin kubeconfig to `k3s/k3s.yaml`. *(Optional overrides: `-e k3s_version=<version>` to pin an exact release like `v1.X.Y+k3sN`, or `-e k3s_channel=<channel>` to pick a release channel.)*

### 4. Deploy Traefik + `metrics-server` on the infra node (`pi-09.lan`)
```bash
ansible-playbook k3s/setup-infra.yml
```
This ensures `pi-09` is labeled and tainted as your dedicated infra/edge node, resolves and deploys the latest stable Traefik bound to ports `80`/`443` on `pi-09.lan`, resolves and deploys Kustomized `metrics-server` atomically pinned to `pi-09`, and waits for both pods to become Ready. *(Optional overrides: `-e traefik_version=<tag>` and/or `-e metrics_server_version=<tag>` in `vX.Y.Z` format.)*

### 5. Verify with `status.sh` (and individual `kubectl` commands)
```bash
mkdir -p ~/.kube
mv k3s/k3s.yaml ~/.kube/config
chmod 600 ~/.kube/config
./pi-cluster/status.sh
```
`./pi-cluster/status.sh` is your one-command end-to-end cluster check (pass `--brief` to skip the live Kubernetes/Traefik/`metrics-server` probes):
- **Node Health table:** All 10 Pis reachable (`pi-10.lan` as `server:active` with `zram`, `pi-01.lan`–`pi-09.lan` as `agent:active`).
- **System & Hardening State table:** Confirms `DOCKER=inactive`, `SWAPPINESS=1` on workers (`100` on `pi-10.lan`), `PAGE-CLUST=3` on workers (`0` on `pi-10.lan`), `SWAP_DEVS=0` on workers (`1` on `pi-10.lan`), `GPU_MEM16=yes`, and `JOURNALD_CAP=yes`.
- **Installed Versions:** Reports live K3s (with skew check), Traefik, `metrics-server`, bundled CoreDNS/`local-path`, and local `kubectl`.
- **Live Kubernetes, Traefik, and `metrics-server` status:** Automatically runs `kubectl get nodes -o wide`, `kubectl get pods -A -o wide`, Traefik `ingressclass` + `/ping` + `:80`/`:443` probes, and `metrics-server` `APIService` + `kubectl top nodes`/`pods -A` (printing `>> <command>` before each block).

*(For ad-hoc inspection or learning, you can also run the individual `kubectl` commands directly—`./pi-cluster/status.sh` already runs all of these automatically:)*
```bash
kubectl get nodes -o wide
kubectl get pods -A -o wide
kubectl top nodes
```
All 9 worker nodes (`pi-01`–`pi-09`) should show `Ready` (with `pi-09` labeled `infra`; `pi-10` is a pure control-plane server with `disable-agent: true`, so it serves the API without registering as a schedulable node), `traefik` and `metrics-server` should both be `Running` on `pi-09`, and `kubectl top nodes` should report live CPU/RAM usage after ~30–60 seconds.

*(If you prefer not to overwrite `~/.kube/config`, run `export KUBECONFIG="$(pwd)/k3s/k3s.yaml"` instead—`install-k3s.yml` already sets `0600` permissions on `k3s/k3s.yaml`.)*

### 5b. Validate Traefik & `metrics-server` directly (reference & deep debugging)

> **Note:** `./pi-cluster/status.sh` already runs the core checks below automatically (`kubectl get ingressclass`, `/ping`, `:80`/`:443` + default TLS cert, `APIService`, `kubectl top nodes`, and `kubectl top pods -A`). Keep these standalone commands handy for learning, targeted debugging, or inspecting pod logs and raw Metrics API JSON:

**Traefik (ingress controller on `pi-09.lan`, ports `80`/`443` via `hostNetwork`):**
```bash
# 1. Confirm pod placement on pi-09, live pinned image tag, and default IngressClass
kubectl -n traefik get deploy,pods -o wide
kubectl -n traefik get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl get ingressclass

# 2. Talk to Traefik's internal /ping health endpoint on pi-09.lan (loopback-only 127.0.0.1:8080)
ssh ubuntu@pi-09.lan 'curl -fsS -i http://127.0.0.1:8080/ping'
# Expected: HTTP/1.1 200 OK + body "OK"

# 3. Talk to Traefik directly over the LAN on ports 80 and 443 from your workstation
curl -sS -i http://pi-09.lan/
# Expected (when no Ingress matches): HTTP/1.1 404 Not Found + "404 page not found"

curl -skS -i https://pi-09.lan/
# Expected (when no TLS Ingress matches): HTTP/2 404 (or HTTP/1.1 404) + "404 page not found"

# Optional: confirm Traefik's default TLS certificate is served on :443
curl -skv https://pi-09.lan/ 2>&1 | grep -E 'subject:|< HTTP/'
# Expected: subject: CN=TRAEFIK DEFAULT CERT + < HTTP/... 404

# 4. Check Traefik startup logs (confirm clean startup, no RBAC/EndpointSlice errors)
kubectl -n traefik logs deploy/traefik --tail=30
```

**`metrics-server` (aggregated Metrics API on `pi-09.lan`, `kube-system`):**
```bash
# 1. Confirm pod placement on pi-09 and live pinned image tag
kubectl -n kube-system get deploy,pods -l k8s-app=metrics-server -o wide
kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'

# 2. Confirm aggregated APIService is Available (proves pi-10 -> pi-09 egress-selector-mode: pod tunnel)
kubectl get apiservice v1beta1.metrics.k8s.io
# Expected: AVAILABLE = True

# 3. Query the raw Metrics API directly and run kubectl top
kubectl get --raw /apis/metrics.k8s.io/v1beta1/nodes | python3 -m json.tool | head -n 30
kubectl top nodes
kubectl top pods -A
```
*(Note: Recent `metrics-server` releases wait until both node and pod metrics succeed at least once before reporting `Ready`. With `--metric-resolution=30s`, allow ~30–60s after a fresh start or upgrade before `Ready` and `kubectl top` respond.)*

### 6. Uninstalling everything in Phase 2 (optional)
If you ever want to tear down the entire K3s cluster and roll all nodes back to the end of Phase 1 (`pi-cluster/`):

```bash
ansible-playbook k3s/uninstall-k3s.yml
```
- **Safety prompt:** Without extra flags, Play 1 pauses and asks you to type `yes` to confirm (pressing Enter, typing anything else, or `Ctrl+C` then `a` safely aborts before touching any Pi).
- **Optional flags:**
  - `-e confirm_uninstall=true` — skips the interactive `yes` prompt (useful for unattended/scripted teardowns).
  - `-e undo_hardening=false` — uninstalls K3s, infra pods, and `zram`, while leaving `pre-k3s-hardening.yml` (`gpu_mem=16`, Docker disabled, `journald` cap) in place.
- **Manual kubeconfig cleanup & rollback verification:** `uninstall-k3s.yml` deletes `k3s/k3s.yaml` automatically, but intentionally does **not** touch `~/.kube/config` in case you manage other clusters there. If you moved `k3s/k3s.yaml` to `~/.kube/config` in Step 5, remove it manually and verify all nodes returned to Phase 1 defaults (`./pi-cluster/status.sh` now checks `DOCKER`, `SWAPPINESS`, `PAGE-CLUST`, `SWAP_DEVS`, `GPU_MEM16`, and `JOURNALD_CAP` automatically):
  ```bash
  rm -f ~/.kube/config
  ./pi-cluster/status.sh
  ```

---

## Monitoring & Utilization

### 1. Full cluster health table — all 10 Pis including `pi-10.lan` (recommended)

Because `pi-10.lan` runs `disable-agent: true` (no local `kubelet`), `kubectl top nodes` only covers the 9 worker nodes (`pi-01`–`pi-09`). Use `pi-cluster/status.sh` from the repository root for a single-command, zero-sudo, zero-overhead view of **every** node in `hosts.ini` (K3s service state, 1m load, RAM used/total/avail, swap or live `zram` `DATA->COMPR`, CPU temp, root `/` disk usage, and OS/hardening tuning), **Installed Versions** (K3s with skew detection, Traefik, `metrics-server`, bundled CoreDNS/`local-path`, and local `kubectl`), **and** live K3s / Traefik / `metrics-server` status checks (pass `--brief` to skip the live Kubernetes/Traefik/`metrics-server` probes):

```bash
./pi-cluster/status.sh          # full cluster health, hardening, versions, & live K8s/Traefik/metrics checks
./pi-cluster/status.sh --brief  # fast OS health, hardening, & installed versions only
```

For deeper ad-hoc OS checks across all nodes:

```bash
# Full memory and swap (including zram0 on pi-10.lan)
./pi-cluster/broadcast.sh free -h

# Root microSD disk usage across all 10 Pis
./pi-cluster/broadcast.sh df -h /

# Detailed zram compression ratio and usage on the control plane (pi-10.lan)
ssh ubuntu@pi-10.lan "free -h && echo '' && zramctl"
```

### 2. Kubernetes-level utilization (standalone commands)

Powered by `metrics-server` running on `pi-09` (wait ~30–60s after rollout for the first scrape; note that `./pi-cluster/status.sh` already runs `kubectl top nodes`, `kubectl top pods -A`, and `kubectl get pods -A -o wide` automatically—keep these handy for ad-hoc sorting or watch loops):

```bash
# Live CPU and RAM usage across all 9 worker nodes (pi-01..pi-09)
kubectl top nodes

# Live CPU and RAM usage per pod across all namespaces, heaviest RAM first
kubectl top pods -A --sort-by=memory

# Live watch of pod placement and status across nodes
kubectl get pods -A -o wide
```

*(Note: `kubectl top nodes` only covers worker nodes running `kubelet` (`pi-01`–`pi-09`); use `./pi-cluster/status.sh` above to monitor `pi-10.lan` alongside all workers. If you later deploy Prometheus/Grafana, you can also run `prometheus-node-exporter` as a lightweight systemd service on `pi-10.lan` and scrape `pi-10.lan:9100` directly.)*

---

## Updating the Cluster (`pi-cluster/update-k3s.sh`)

To upgrade K3s (master + workers + bundled CoreDNS/`local-path-provisioner`), external ecosystem components (Traefik, `metrics-server`), and your workstation `kubectl` without losing cluster state or persistent data, run `pi-cluster/update-k3s.sh` from the repository root:

```bash
# Default interactive mode: inspects live versions, runs pre-flight checks,
# displays the Upgrade Plan table, lets you pick any eligible version (or skip)
# per component (Enter = latest eligible), and asks [y/N] before changing anything
./pi-cluster/update-k3s.sh
```

### Common Options
```bash
# Read-only check, upgrade plan, and full list of available versions (zero mutations, zero sudo)
./pi-cluster/update-k3s.sh --check

# Upgrade only specific components (subset of: k3s,traefik,metrics-server,kubectl)
./pi-cluster/update-k3s.sh --only k3s --stagger 90
./pi-cluster/update-k3s.sh --only traefik,metrics-server

# Skip workstation kubectl (cluster-only, non-interactive; auto-selects latest eligible)
./pi-cluster/update-k3s.sh --skip kubectl -y

# Cherry-pick exact target versions via CLI (still enforces Kubernetes skew rules)
./pi-cluster/update-k3s.sh --k3s-version <k3s-version> --traefik-version <traefik-tag> \
  --metrics-server-version <metrics-server-tag> --kubectl-version <kubectl-version>
```

All flags: `--help`, `--check`/`--dry-run`, `-y`/`--yes`, `--only <csv>`, `--skip <csv>`, `--k3s-channel <chan>`, `--k3s-version <ver>`, `--traefik-version <tag>`, `--metrics-server-version <tag>`, `--kubectl-version <ver>`, `--stagger <sec>` (default `60`, minimum `60`), `--drain-infra`, `--no-auto-rollback`, and `--rollback [latest|<dir>]`. *(Tracked repo files are version-agnostic and never modified by `update-k3s.sh`; `--no-repo-sync` is still accepted as a backwards-compatible no-op.)*

### Interactive Per-Component Version Picker & Upgrade Considerations
- **Enumerating all stable intermediate releases:** In default interactive mode (and `--check`), `update-k3s.sh` discovers each component's authoritative latest stable ceiling and uses Git Protocol v2 (`git ls-remote --tags --refs`, zero GitHub REST API rate limits) to list **every** stable release between your currently installed version and the eligible ceiling (oldest -> newest). Press `Enter` for latest eligible, pick any numbered version, or press `s` to skip that component.
- **Kubernetes +1 minor stepping rule:** Kubernetes forbids skipping minor versions on control-plane upgrades. If K3s `stable` is 2+ minors ahead of your cluster, `update-k3s.sh` caps eligible K3s targets to `v1.<current_minor + 1>` so you can verify cluster health before running `update-k3s.sh` again for the next minor hop.
- **Major-version jump risk (e.g., Traefik major upgrades):** All stable Traefik (`vX.Y.Z`) and `metrics-server` (`vX.Y.Z`) releases across majors are discoverable and selectable. Whenever an available release crosses a major version boundary (`target_major > current_major`), `update-k3s.sh` flags it with `[MAJOR - may have breaking flag/RBAC changes]` in the picker, in the final confirmation summary, and as a loud warning in `-y` mode—review release notes, CLI flags in `k3s/infra/traefik.yaml`, and RBAC rules before confirming a major jump.
- **`kubectl` ±1 minor skew coupling:** Because `kubectl` is supported within ±1 minor of `kube-apiserver`, `update-k3s.sh` recomputes `kubectl`'s target (`stable-1.<effective_minor>.txt`) and skew window **after** your K3s selection (including if you step to an intermediate K3s minor or skip K3s). If your workstation `kubectl` is newer than an older cluster, `update-k3s.sh` offers eligible releases matching the cluster's minor to bring it back into alignment.

### Testing an Older-Version Install -> Interactive Upgrade
Because every playbook and script accepts explicit version parameters, you can cleanly verify upgrades end-to-end by tearing down, installing older compatible releases, checking `./pi-cluster/status.sh`, and walking through `./pi-cluster/update-k3s.sh`:

```bash
# 1. Tear down Phase 2 (or pass -e undo_hardening=false to keep pre-K3s hardening)
ansible-playbook k3s/uninstall-k3s.yml -e undo_hardening=false
rm -f ~/.kube/config

# 2. Install specific older releases (substitute real older tags for <...>)
#    Minimum manifest baselines: Traefik >= 3.1 (EndpointSlices RBAC), metrics-server >= 0.7 (--secure-port=10250)
ansible-playbook k3s/install-k3s.yml -e k3s_version=<older-k3s-version>
ansible-playbook k3s/setup-infra.yml -e traefik_version=<older-traefik-tag> -e metrics_server_version=<older-ms-tag>
mkdir -p ~/.kube && mv k3s/k3s.yaml ~/.kube/config && chmod 600 ~/.kube/config

# Optional: also install a matching older workstation kubectl
KUBECTL_VERSION=<older-kubectl-version> # then run Step 2 under "Preparing the Base / Connecting Machine"

# 3. Inspect installed versions, then run interactive upgrade picker
./pi-cluster/status.sh
./pi-cluster/update-k3s.sh
```

### How the Upgrade Sequence Protects 1 GB Pi 3Bs & Your Data
1. **Pre-flight gates:** Verifies SSH reachability across all Pis, requires `>= 600 MiB` free and `< 85%` used on `/` per node, checks `zram0` on the master, resolves every worker's Kubernetes node name (`node-name:` or lowercase short hostname), verifies every worker is `Ready` and not cordoned, and checks `kubectl get pdb -A` for zero-disruption PDBs that would deadlock `kubectl drain`.
2. **Kubernetes version skew & compatibility gates:** Enforces +1 minor max stepping on K3s, refuses unsafe downgrades (directing to `--rollback`), flags pre-existing worker/master skew, validates `|kubectl_minor - effective_cluster_minor| <= 1`, and flags any major-version ecosystem jumps.
3. **Single workstation download + direct-to-ext4 staging:** Downloads and SHA-256 verifies `k3s-arm64` **once** on your laptop (10× less WAN traffic across the GL.iNet Opal router) and streams directly to `/usr/local/bin/.k3s.new` on ext4 (never touching Ubuntu 26.04's RAM-backed `/tmp` `tmpfs`), preserving `/etc/rancher/k3s/config.yaml` and `k3s-agent.service.env` intact.
4. **Master first (`pi-10.lan`) with cold WAL-safe SQLite checkpoint:** Stops `k3s` briefly (worker pods keep serving via `containerd-shim`), archives `/var/lib/rancher/k3s/server/{db,token,tls,cred}` + `/etc/rancher/k3s/config.yaml` (plus uncompressed `k3s.prev`) under `umask 077`, streams a SHA-256-verified copy to your workstation, atomically swaps `/usr/local/bin/k3s`, restarts `k3s`, and waits up to 240s for `/readyz == ok` plus bundled `coredns`/`local-path-provisioner` rollouts.
5. **Workers 1-by-1, staggered >= 60s (`--stagger`):**
   - **Compute workers (`pi-01`–`pi-08`):** Waits for `coredns` Ready -> drains (`--ignore-daemonsets --delete-emptydir-data --timeout=180s`, no `--force`) -> swaps binary -> waits for `Ready` at target `kubeletVersion` -> uncordons -> sleeps `${STAGGER}`s.
   - **Infra worker (`pi-09.lan`):** Upgraded last. By default skips `drain` (since single-replica `hostNetwork` Traefik and `metrics-server` are pinned exclusively to `pi-09` and cannot reschedule, `containerd-shim` keeps serving traffic across the agent restart with near-zero ingress downtime; pass `--drain-infra` if you explicitly want to drain it).
6. **Ecosystem updates (`traefik`, `metrics-server`):** Pre-pulls new container images on `pi-09.lan` (`sudo k3s crictl pull`) before `kubectl apply --dry-run=server` + `apply` to shrink Traefik's `Recreate` ingress blip to ~3–5 seconds. Applies resolved tags purely on temporary staged copies so tracked git files (`k3s/infra/traefik.yaml`, `k3s/setup-infra.yml`) stay 100% clean.
7. **Post-upgrade check:** Verifies all nodes `Ready`, retries `kubectl top nodes` (proving `egress-selector-mode: pod` + `metrics-server` end-to-end), and prints `./pi-cluster/status.sh` (including the Installed Versions summary). For deeper direct checks against Traefik (`127.0.0.1:8080/ping`, ports `80`/`443`) and `metrics-server` (`APIService`, raw metrics endpoint), see [Step 5b above](#5b-validate-traefik--metrics-server-directly).

### Checkpoints & Rollback
Every mutating run creates a `0700` checkpoint outside the repo at `~/.local/share/pi-cluster-k3s-backups/<YYYYMMDD-HHMMSS>/` (with a `latest` symlink) and per-node backups under `/var/backups/k3s-upgrade/<YYYYMMDD-HHMMSS>/` (auto-pruning older checkpoints to keep the last 2).

- **Automatic per-phase rollback:** Enabled by default (`--no-auto-rollback` to disable).
  - If **master** fails to come up, `k3s` is stopped, post-upgrade `/var/lib/rancher/k3s/server/db/*` (`-wal`/`-shm`) is wiped, and the pre-upgrade SQLite DB, token, TLS certs, `config.yaml`, and prior `k3s` binary are restored before any worker is touched.
  - If a **worker** fails, it is uncordoned and reverted to `k3s.prev` while remaining workers stay untouched.
  - If **Traefik** or **`metrics-server`** fails rollout, only that Deployment is rolled back using clean checkpointed manifests (`old-components.yaml` cached for offline rollback)—`state.db` is **never** touched.
- **Manual full rollback:**
  ```bash
  ./pi-cluster/update-k3s.sh --rollback latest
  # or specify a checkpoint directory explicitly:
  ./pi-cluster/update-k3s.sh --rollback ~/.local/share/pi-cluster-k3s-backups/<timestamp>
  ```
  `--rollback` strictly reverses the upgrade order (`kubectl` -> `metrics-server` -> `traefik` -> upgraded **workers FIRST** staggered >= 60s -> **master + SQLite DB LAST**) so workers never exceed the master's Kubernetes minor version.
  > **Note on SQLite DB rollback:** Restoring `state.db` reverts Kubernetes API object changes made after the checkpoint timestamp (deployments, secrets, configmaps created/edited afterward). On-disk worker persistent volume data (`/var/lib/rancher/k3s/storage`) is untouched.

---

## Troubleshooting & Recovery (If `pi-10.lan` Locks Up / Runs Out of Memory)

If `pi-10.lan` ever becomes completely unresponsive to SSH due to a memory spike and `k3s.service` keeps locking it up on boot, you can recover it offline in ~30 seconds without re-flashing the SD card:

1. **Power off `pi-10`** and insert its microSD card into your laptop.
2. **Check the root `ext4` partition** with `lsblk` (typically `/dev/sda2` or `/dev/mmcblk0p2` — substitute your actual device below!), run a filesystem check, mount it, and disable `k3s.service` autostart:
   ```bash
   sudo umount /dev/sda?* 2>/dev/null || true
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
   - If you ever *do* want a completely fresh reinstall from scratch, run `ansible-playbook k3s/uninstall-k3s.yml` (or pass `-e undo_hardening=false` to keep pre-K3s hardening) before re-running Phase 2—and remove `~/.kube/config` manually if you moved `k3s/k3s.yaml` there.
   - If `kubectl get nodes` shows a leftover stale `pi-10 NotReady` entry from before `disable-agent: true` was enabled, remove it with `kubectl delete node pi-10`.
