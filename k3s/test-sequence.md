# K3s End-to-End Test Sequence

## Goals of This Test
This walkthrough exercises the full lifecycle of the Phase 2 K3s cluster on all 10 Raspberry Pis from start to finish:
1. **Clean Teardown (`uninstall-k3s.yml`)**: Confirm a full rollback cleanly returns every Pi to the Phase 1 baseline (no K3s, no `zram`, Docker active, default sysctls, no `gpu_mem=16`).
2. **Explicit Older-Version Install (CLI Version Cherry-Picking)**: Confirm `install-k3s.yml`, `setup-infra.yml`, and workstation `kubectl` all honor explicit older version parameters cleanly.
3. **Installed Version Visibility (`status.sh`)**: Confirm `./pi-cluster/status.sh` reports accurate live versions across K3s (master + workers with skew detection), Traefik, `metrics-server`, bundled add-ons, and workstation `kubectl` in every state.
4. **In-Place Interactive Upgrade (`update-k3s.sh`)**: Confirm `--check`, the interactive per-component version picker, master-first cold SQLite checkpointing, ≥ 60s staggered worker upgrades, Traefik/`metrics-server`/`kubectl` updates, and post-upgrade health checks all succeed without modifying any tracked git files.
5. **Fresh Default Install (Minimal Parameters)**: Confirm a second teardown followed by the default zero-parameter playbooks automatically resolves and installs the latest stable versions of everything and passes full Traefik + `metrics-server` validation.

---

## Prerequisites
Run every command below from the **repository root** on your control workstation (`ubuntu-dolphin`) after pulling the latest changes:

```bash
git pull
ssh-add -l || ssh-add ~/.ssh/id_ed25519
ansible pis -m ping
```
Confirm all 10 Pis return `pong` before starting.

---

## Stage 1 — Full Teardown #1 (Return to Clean Phase 1 Baseline)

1. Run the Phase 2 undo playbook (type `yes` when prompted):
   ```bash
   ansible-playbook k3s/uninstall-k3s.yml
   ```
   *(Nodes reboot staggered 1 minute apart; allow ~12 minutes for all 10 Pis to return.)*

2. Remove your local kubeconfig (intentionally left untouched by `uninstall-k3s.yml`):
   ```bash
   rm -f ~/.kube/config
   ```

3. Verify all 10 Pis are back to clean Phase 1 defaults (`./pi-cluster/status.sh` reports `K3S: none`, `894M` RAM, `DOCKER=active`, `SWAPPINESS=60`, `PAGE-CLUST=3`, `SWAP_DEVS=0`, `GPU_MEM16=no`, `JOURNALD_CAP=no`, and `K3s: not installed`):
   ```bash
   ./pi-cluster/status.sh
   ```

---

## Stage 2 — Install Older Compatible Versions (CLI Version Cherry-Picking)

### 2a. Run pre-K3s hardening
```bash
ansible-playbook k3s/pre-k3s-hardening.yml
```
*(Because `gpu_mem=16` is re-applied, all 10 Pis reboot staggered 1 minute apart and return with `943M` total RAM and Docker/containerd stopped.)*

### 2b. Pick real older stable versions dynamically
Run this snippet to query upstream releases (zero GitHub REST API rate limits) and populate shell variables for one-minor-older K3s + matching `kubectl` and a few releases behind for Traefik and `metrics-server` (staying above minimum manifest baselines: Traefik ≥ 3.1, `metrics-server` ≥ 0.7):

```bash
# Discover current K3s stable minor and pick the previous minor channel (1 minor older)
K3S_CHANNELS_JSON="$(curl -fsSL -H 'Accept: application/json' https://update.k3s.io/v1-release/channels)"
LATEST_K3S="$(python3 -c 'import sys,json; data=json.load(sys.stdin)["data"]; print(next(x["latest"] for x in data if x.get("name")=="stable"))' <<<"$K3S_CHANNELS_JSON")"
STABLE_MINOR="$(echo "$LATEST_K3S" | sed -E 's/^v1\.([0-9]+)\..*/\1/')"
OLD_MINOR="$((STABLE_MINOR - 1))"
OLD_K3S_VER="$(python3 -c 'import sys,json; ch=sys.argv[1]; data=json.load(sys.stdin)["data"]; print(next(x["latest"] for x in data if x.get("name")==ch))' "v1.${OLD_MINOR}" <<<"$K3S_CHANNELS_JSON")"

# Pick a matching older workstation kubectl for OLD_MINOR
OLD_KUBECTL_VER="$(curl -fsSL "https://dl.k8s.io/release/stable-1.${OLD_MINOR}.txt")"

# Pick an older stable Traefik (~3 releases behind latest) and metrics-server (~2 releases behind latest)
OLD_TRAEFIK_VER="$(GIT_TERMINAL_PROMPT=0 git -c protocol.version=2 ls-remote --tags --refs https://github.com/traefik/traefik.git 'refs/tags/v*' \
  | awk '{sub("refs/tags/", "", $2); print $2}' \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 4 | head -n 1)"

OLD_MS_VER="$(GIT_TERMINAL_PROMPT=0 git -c protocol.version=2 ls-remote --tags --refs https://github.com/kubernetes-sigs/metrics-server.git 'refs/tags/v*' \
  | awk '{sub("refs/tags/", "", $2); print $2}' \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 3 | head -n 1)"

printf "Chosen older versions:\n  OLD_K3S_VER=%s\n  OLD_TRAEFIK_VER=%s\n  OLD_MS_VER=%s\n  OLD_KUBECTL_VER=%s\n" \
  "$OLD_K3S_VER" "$OLD_TRAEFIK_VER" "$OLD_MS_VER" "$OLD_KUBECTL_VER"
```
Verify none of the four variables are empty (and override any variable manually if you prefer a different older release).

### 2c. Install the older versions across the cluster & workstation
```bash
# 1. Install older K3s (master + version-pinned workers)
ansible-playbook k3s/install-k3s.yml -e "k3s_version=${OLD_K3S_VER}"

# 2. Install older Traefik and metrics-server on pi-09.lan
ansible-playbook k3s/setup-infra.yml \
  -e "traefik_version=${OLD_TRAEFIK_VER}" \
  -e "metrics_server_version=${OLD_MS_VER}"

# 3. Install kubeconfig
mkdir -p ~/.kube
mv k3s/k3s.yaml ~/.kube/config
chmod 600 ~/.kube/config

# 4. Install matching older workstation kubectl (replace amd64 with arm64 on ARM laptops)
curl -LO "https://dl.k8s.io/release/${OLD_KUBECTL_VER}/bin/linux/amd64/kubectl"
curl -LO "https://dl.k8s.io/release/${OLD_KUBECTL_VER}/bin/linux/amd64/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | sha256sum --check
sudo install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl
rm -f kubectl kubectl.sha256
kubectl version --client
```

### 2d. Verify the older-version baseline
```bash
./pi-cluster/status.sh
kubectl version
```
Confirm in the `status.sh` output (which now covers node health, hardening state, installed versions, `kubectl get nodes/pods`, Traefik `ingressclass` + `/ping` + `:80`/`:443`, and `metrics-server` `APIService` + `kubectl top`):
- **10/10 reachable** (`pi-10.lan` `server:active` with `zram`, `pi-01`–`pi-09` `agent:active`) and hardened (`DOCKER=inactive`, `GPU_MEM16=yes`, `JOURNALD_CAP=yes`).
- **Installed Versions** matches `OLD_K3S_VER`, `OLD_TRAEFIK_VER`, `OLD_MS_VER`, and `OLD_KUBECTL_VER` with zero skew.
- All 9 workers are `Ready`, Traefik `/ping` returns `200 OK` + `:80`/`:443` return `404` (`TRAEFIK DEFAULT CERT`), `metrics-server` `APIService` is `AVAILABLE = True`, and `kubectl top nodes` returns live CPU/RAM (allow ~30–60s after start if `kubectl top` is still warming up).

---

## Stage 3 — Upgrade Everything to Latest (`pi-cluster/update-k3s.sh`)

### 3a. Preview the upgrade plan (read-only)
```bash
./pi-cluster/update-k3s.sh --check
```
Confirm:
- Zero mutations and zero `sudo` prompts.
- All 4 components (`k3s`, `traefik`, `metrics-server`, `kubectl`) show `upgrade` with available intermediate stable versions listed below the plan table.

### 3b. Run the interactive upgrade
```bash
./pi-cluster/update-k3s.sh
```
Walk through the interactive prompts:
1. For each component (**K3s** → **Traefik** → **`metrics-server`** → **`kubectl`**), inspect the numbered list of stable versions between installed and latest.
2. Press **Enter** to accept the latest stable default (or pick an intermediate version if you want to test multi-step upgrading, then re-run `update-k3s.sh` to finish reaching latest).
3. Review the **Confirmed Upgrade Selection** summary and type `y` to proceed.
4. *(Wall time: expect ~15–20 minutes while `pi-10.lan` takes a cold WAL-safe SQLite checkpoint and upgrades first, followed by all 9 workers 1-by-1 staggered 60s apart, then pre-pulled Traefik & `metrics-server` rollouts, then workstation `kubectl`.)*

### 3c. Validate everything after the upgrade
*(Note: `update-k3s.sh` already ran `./pi-cluster/status.sh` at the end of Phase 5, covering node health, hardening, versions, `kubectl get nodes/pods`, Traefik `/ping` + `:80`/`:443`, and `metrics-server` `APIService` + `kubectl top`. Run these follow-up checks for logs, raw Metrics API, git cleanliness, and idempotency:)*
```bash
# 1. Confirm client & server versions plus optional deep checks (Traefik logs & raw Metrics API JSON)
kubectl version
kubectl -n traefik logs deploy/traefik --tail=20
kubectl get --raw /apis/metrics.k8s.io/v1beta1/nodes | python3 -m json.tool | head -n 30

# 2. Confirm zero tracked git drift, idempotent setup-infra re-run, and everything up-to-date
git status --short
ansible-playbook k3s/setup-infra.yml
./pi-cluster/update-k3s.sh --check
```
Confirm:
- `git status --short` shows **no modified tracked files**.
- Re-running `ansible-playbook k3s/setup-infra.yml` preserves the upgraded live versions with zero pod restarts (`unchanged`).
- `./pi-cluster/update-k3s.sh --check` reports all 4 components `up-to-date`.

---

## Stage 4 — Full Teardown #2 (Reset Again to Phase 1 Baseline)

1. Tear down Phase 2 completely (type `yes` when prompted):
   ```bash
   ansible-playbook k3s/uninstall-k3s.yml
   ```

2. Clean up local kubeconfig and verify all 10 Pis returned to Phase 1 defaults (`K3S: none`, `894M` RAM, `DOCKER=active`, `SWAPPINESS=60`, `PAGE-CLUST=3`, `SWAP_DEVS=0`, `GPU_MEM16=no`, `JOURNALD_CAP=no`):
   ```bash
   rm -f ~/.kube/config
   ./pi-cluster/status.sh
   ```

---

## Stage 5 — Fresh Minimal-Parameter Install of Latest Everything

1. Run the three Phase 2 playbooks chained with **zero extra parameters** (every component resolves its latest stable version automatically):
   ```bash
   ansible-playbook k3s/pre-k3s-hardening.yml && \
   ansible-playbook k3s/install-k3s.yml && \
   ansible-playbook k3s/setup-infra.yml
   ```

2. Move the fetched kubeconfig into place:
   ```bash
   mkdir -p ~/.kube
   mv k3s/k3s.yaml ~/.kube/config
   chmod 600 ~/.kube/config
   ```
   *(Workstation `kubectl` is already at latest stable from Stage 3; on a brand-new workstation, install it with the `stable.txt` snippet in [`k3s/README.md`](README.md).)*

3. Final end-to-end verification (`status.sh` runs node health, hardening state, installed versions, `kubectl get nodes/pods`, Traefik `ingressclass`/`/ping`/`:80`/`:443`, and `metrics-server` `APIService`/`kubectl top` automatically):
   ```bash
   ./pi-cluster/status.sh
   kubectl version
   ./pi-cluster/update-k3s.sh --check
   git status --short
   ```
   All 10 Pis should be reachable (`pi-10.lan` `server:active` with `zram`, `pi-01`–`pi-09` `agent:active`), hardened (`DOCKER=inactive`, `GPU_MEM16=yes`, `JOURNALD_CAP=yes`), all 9 workers `Ready` with zero version skew, Traefik & `metrics-server` healthy on `pi-09.lan`, `./pi-cluster/update-k3s.sh --check` showing all 4 components `up-to-date`, and `git status --short` completely clean.
