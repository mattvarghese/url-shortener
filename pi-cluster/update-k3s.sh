#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TRAEFIK_MANIFEST="${REPO_ROOT}/k3s/infra/traefik.yaml"
MS_KUSTOMIZE_DIR="${REPO_ROOT}/k3s/infra/metrics-server"

BACKUP_ROOT="${K3S_BACKUP_ROOT:-${HOME}/.local/share/pi-cluster-k3s-backups}"
REMOTE_BACKUP_ROOT="/var/backups/k3s-upgrade"
MAX_BACKUPS=2

# CLI defaults
DRY_RUN=0
AUTO_YES=0
STAGGER_SECONDS=60
DRAIN_INFRA=0
AUTO_ROLLBACK=1
ONLY_CSV=""
SKIP_CSV=""
K3S_CHANNEL="stable"
K3S_CHANNEL_SET=0
PIN_K3S_VER=""
PIN_TRAEFIK_VER=""
PIN_MS_VER=""
PIN_KUBECTL_VER=""
ROLLBACK_MODE=0
ROLLBACK_TARGET="latest"

DO_K3S=1
DO_TRAEFIK=1
DO_MS=1
DO_KUBECTL=1

# Runtime state
RUN_TS=""
CKPT_DIR=""
STAGE_DIR=""
LOCK_FD=""

# Checkpoint metadata (persisted safely as KEY=VALUE without shell eval)
CKPT_RUN_TS=""
CKPT_OLD_K3S_VER=""
CKPT_TARGET_K3S_VER=""
CKPT_K3S_PREV_SHA256=""
CKPT_MASTER_STATE_SHA256=""
CKPT_MASTER_UPGRADED="0"
CKPT_UPGRADED_WORKERS=""
CKPT_OLD_TRAEFIK_TAG=""
CKPT_TARGET_TRAEFIK_TAG=""
CKPT_TRAEFIK_UPGRADED="0"
CKPT_REPO_TRAEFIK_SYNCED="0"
CKPT_OLD_MS_VER=""
CKPT_TARGET_MS_VER=""
CKPT_MS_UPGRADED="0"
CKPT_REPO_MS_SYNCED="0"
CKPT_OLD_KUBECTL_VER=""
CKPT_TARGET_KUBECTL_VER=""
CKPT_KUBECTL_UPGRADED="0"
CKPT_KUBECTL_PATH=""

# Discovered live cluster state
CUR_K3S_VER=""
TARGET_K3S_VER=""
K3S_ACTION=""
K3S_NOTES=""
K3S_ARCH=""
K3S_BIN_NAME=""
K3S_SHA_NAME=""
K3S_MASTER_NEEDS_UPDATE=0
K3S_ANY_WORKER_NEEDS_UPDATE=0
WORKER_K8S_NAMES=()
WORKER_CUR_VERS=()
WORKER_IS_INFRA=()
K3S_CANDIDATES=()
EFFECTIVE_CLUSTER_MINOR=""

CUR_TRAEFIK_TAG=""
TARGET_TRAEFIK_TAG=""
TRAEFIK_ACTION=""
TRAEFIK_NOTES=""
TRAEFIK_CANDIDATES=()

CUR_MS_VER=""
TARGET_MS_VER=""
MS_ACTION=""
MS_NOTES=""
MS_CANDIDATES=()

CUR_KUBECTL_VER=""
TARGET_KUBECTL_VER=""
KUBECTL_ACTION=""
KUBECTL_NOTES=""
KUBECTL_CANDIDATES=()
KUBECTL_BIN_PATH=""
LOCAL_ARCH=""
GIT_WARNED=0

STAGED_K3S_BIN=""
STAGED_K3S_SHA=""

usage() {
    cat <<EOF
Usage: $0 [options]

Safely upgrades K3s (master first, then workers 1-by-1 with >=60s stagger),
installed ecosystem components (Traefik, metrics-server), and local
kubectl with WAL-safe SQLite checkpointing and rollback support.

Default (no arguments): interactive mode — inspects live cluster versions,
checks compatibility/disk/PDBs, prints the Upgrade Plan, lets you choose
exact target versions (or skip) per component, and asks for final confirmation
before making any changes.

Options:
  -h, --help                     Show this help message
      --check, --dry-run         Read-only version discovery, pre-flight checks,
                                 and upgrade plan with available versions (zero mutations)
  -y, --yes                      Skip interactive version picker & confirmation (picks latest eligible)
      --only <csv>               Upgrade only listed components (subset of:
                                 k3s,traefik,metrics-server,kubectl)
      --skip <csv>               Skip listed components (mutually exclusive with --only)
      --k3s-channel <channel>    K3s release channel (default: stable)
      --k3s-version <ver>        Pin exact K3s version (format: v1.X.Y+k3sN)
      --traefik-version <tag>    Pin exact Traefik release tag (format: vX.Y.Z)
      --metrics-server-version <tag>
                                 Pin exact metrics-server tag (format: vX.Y.Z)
      --kubectl-version <ver>    Pin exact kubectl version (format: v1.X.Y)
      --stagger <seconds>        Seconds between node restarts (default: 60, min: 60)
      --drain-infra              Also drain [k3s_infra] node during agent upgrade
                                 (default skips drain on infra node to avoid ingress outage)
      --no-auto-rollback         Do not auto-rollback on phase failure (for debugging)
      --rollback [latest|<dir>]  Roll back cluster/workstation from a saved checkpoint

Examples:
  $0                             # Interactive plan + per-component version picker + upgrade
  $0 --check                     # Read-only check, plan, and available versions
  $0 --only k3s --stagger 90     # Upgrade only K3s with 90s stagger between nodes
  $0 --skip kubectl -y           # Non-interactive cluster-only upgrade to latest eligible
  $0 --rollback latest           # Roll back from the most recent checkpoint
EOF
}

log() {
    printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"
}

warn() {
    printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*" >&2
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2
    exit 1
}

cleanup() {
    if [ -n "${STAGE_DIR:-}" ] && [ -d "${STAGE_DIR}" ]; then
        rm -rf "${STAGE_DIR}"
    fi
}
trap cleanup EXIT

refresh_sudo_ticket() {
    if [ "$KUBECTL_ACTION" = "upgrade" ] || [ "$CKPT_KUBECTL_UPGRADED" = "1" ]; then
        sudo -n -v 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# CLI Argument Parsing
# ---------------------------------------------------------------------------
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --check|--dry-run)
                DRY_RUN=1
                shift
                ;;
            -y|--yes)
                AUTO_YES=1
                shift
                ;;
            --only)
                [ "$#" -ge 2 ] || die "--only requires a comma-separated component list."
                ONLY_CSV="$2"
                shift 2
                ;;
            --only=*)
                ONLY_CSV="${1#*=}"
                shift
                ;;
            --skip)
                [ "$#" -ge 2 ] || die "--skip requires a comma-separated component list."
                SKIP_CSV="$2"
                shift 2
                ;;
            --skip=*)
                SKIP_CSV="${1#*=}"
                shift
                ;;
            --k3s-channel)
                [ "$#" -ge 2 ] || die "--k3s-channel requires a value."
                K3S_CHANNEL="$2"
                K3S_CHANNEL_SET=1
                shift 2
                ;;
            --k3s-channel=*)
                K3S_CHANNEL="${1#*=}"
                K3S_CHANNEL_SET=1
                shift
                ;;
            --k3s-version)
                [ "$#" -ge 2 ] || die "--k3s-version requires a value."
                PIN_K3S_VER="$2"
                shift 2
                ;;
            --k3s-version=*)
                PIN_K3S_VER="${1#*=}"
                shift
                ;;
            --traefik-version)
                [ "$#" -ge 2 ] || die "--traefik-version requires a value."
                PIN_TRAEFIK_VER="$2"
                shift 2
                ;;
            --traefik-version=*)
                PIN_TRAEFIK_VER="${1#*=}"
                shift
                ;;
            --metrics-server-version)
                [ "$#" -ge 2 ] || die "--metrics-server-version requires a value."
                PIN_MS_VER="$2"
                shift 2
                ;;
            --metrics-server-version=*)
                PIN_MS_VER="${1#*=}"
                shift
                ;;
            --kubectl-version)
                [ "$#" -ge 2 ] || die "--kubectl-version requires a value."
                PIN_KUBECTL_VER="$2"
                shift 2
                ;;
            --kubectl-version=*)
                PIN_KUBECTL_VER="${1#*=}"
                shift
                ;;
            --stagger)
                [ "$#" -ge 2 ] || die "--stagger requires an integer >= 60."
                STAGGER_SECONDS="$2"
                shift 2
                ;;
            --stagger=*)
                STAGGER_SECONDS="${1#*=}"
                shift
                ;;
            --drain-infra)
                DRAIN_INFRA=1
                shift
                ;;
            --no-repo-sync)
                # Backwards-compatible no-op: tracked repo files are now version-agnostic and never modified
                shift
                ;;
            --no-auto-rollback)
                AUTO_ROLLBACK=0
                shift
                ;;
            --rollback)
                ROLLBACK_MODE=1
                if [ "$#" -ge 2 ] && [[ "$2" != -* ]]; then
                    ROLLBACK_TARGET="$2"
                    shift 2
                else
                    ROLLBACK_TARGET="latest"
                    shift
                fi
                ;;
            --rollback=*)
                ROLLBACK_MODE=1
                ROLLBACK_TARGET="${1#*=}"
                [ -n "$ROLLBACK_TARGET" ] || ROLLBACK_TARGET="latest"
                shift
                ;;
            *)
                die "Unknown argument '$1'. Run '$0 --help' for usage."
                ;;
        esac
    done

    if [[ ! "$STAGGER_SECONDS" =~ ^[0-9]+$ ]] || [ "$STAGGER_SECONDS" -lt 60 ]; then
        die "--stagger must be an integer >= 60 seconds (got '${STAGGER_SECONDS}')."
    fi

    if [ -n "$ONLY_CSV" ] && [ -n "$SKIP_CSV" ]; then
        die "--only and --skip cannot be used together."
    fi

    if [ -n "$PIN_K3S_VER" ] && [ "$K3S_CHANNEL_SET" -eq 1 ]; then
        die "--k3s-version and --k3s-channel cannot be used together."
    fi

    if [ -n "$PIN_K3S_VER" ] && [[ ! "$PIN_K3S_VER" =~ ^v1\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]]; then
        die "Invalid --k3s-version '${PIN_K3S_VER}'. Expected format: v1.X.Y+k3sN."
    fi

    if [ -n "$PIN_TRAEFIK_VER" ]; then
        if [[ ! "$PIN_TRAEFIK_VER" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            die "Invalid --traefik-version '${PIN_TRAEFIK_VER}'. Expected exact release tag: vX.Y.Z."
        fi
        local t_pin_rest="${PIN_TRAEFIK_VER#v}"
        local t_pin_maj="${t_pin_rest%%.*}"
        local t_pin_min="${t_pin_rest#*.}"
        t_pin_min="${t_pin_min%%.*}"
        if [ "$t_pin_maj" -lt 3 ] || { [ "$t_pin_maj" -eq 3 ] && [ "$t_pin_min" -lt 1 ]; }; then
            warn "traefik.yaml uses EndpointSlices RBAC; Traefik < 3.1 may fail RBAC checks."
        fi
    fi

    if [ -n "$PIN_MS_VER" ] && [[ ! "$PIN_MS_VER" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        die "Invalid --metrics-server-version '${PIN_MS_VER}'. Expected format: vX.Y.Z."
    fi

    if [ -n "$PIN_KUBECTL_VER" ] && [[ ! "$PIN_KUBECTL_VER" =~ ^v1\.[0-9]+\.[0-9]+$ ]]; then
        die "Invalid --kubectl-version '${PIN_KUBECTL_VER}'. Expected format: v1.X.Y."
    fi

    if [ -n "$ONLY_CSV" ]; then
        DO_K3S=0; DO_TRAEFIK=0; DO_MS=0; DO_KUBECTL=0
        local item
        IFS=',' read -r -a items <<< "$ONLY_CSV"
        for item in "${items[@]}"; do
            case "$item" in
                k3s) DO_K3S=1 ;;
                traefik) DO_TRAEFIK=1 ;;
                metrics-server) DO_MS=1 ;;
                kubectl) DO_KUBECTL=1 ;;
                *) die "Unknown component '${item}' in --only. Valid: k3s,traefik,metrics-server,kubectl" ;;
            esac
        done
    elif [ -n "$SKIP_CSV" ]; then
        local item
        IFS=',' read -r -a items <<< "$SKIP_CSV"
        for item in "${items[@]}"; do
            case "$item" in
                k3s) DO_K3S=0 ;;
                traefik) DO_TRAEFIK=0 ;;
                metrics-server) DO_MS=0 ;;
                kubectl) DO_KUBECTL=0 ;;
                *) die "Unknown component '${item}' in --skip. Valid: k3s,traefik,metrics-server,kubectl" ;;
            esac
        done
    fi
}

# ---------------------------------------------------------------------------
# SSH Helpers
# ---------------------------------------------------------------------------
ssh_run() {
    local user="$1" host="$2"
    shift 2
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 \
        ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
        "${user}@${host}" "$@"
}

ssh_run_stdin() {
    local user="$1" host="$2"
    shift 2
    ssh -o BatchMode=yes -o ConnectTimeout=10 \
        ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
        "${user}@${host}" "$@"
}

master_ssh() {
    ssh_run "$MASTER_USER" "$MASTER_HOST" "$@"
}

master_ssh_stdin() {
    ssh_run_stdin "$MASTER_USER" "$MASTER_HOST" "$@"
}

# ---------------------------------------------------------------------------
# Locking & Checkpoint Persistence (Safe KEY=VALUE without shell source/eval)
# ---------------------------------------------------------------------------
acquire_lock() {
    (
        umask 077
        mkdir -p "$BACKUP_ROOT"
        chmod 0700 "$BACKUP_ROOT"
    )
    exec {LOCK_FD}>"${BACKUP_ROOT}/.lock"
    if ! flock -n "$LOCK_FD"; then
        die "Another update-k3s.sh process holds ${BACKUP_ROOT}/.lock. Wait for it to finish."
    fi
}

save_checkpoint_env() {
    local tmp_file="${CKPT_DIR}/checkpoint.env.tmp"
    (
        umask 077
        cat > "$tmp_file" <<EOF
CKPT_RUN_TS=${CKPT_RUN_TS}
CKPT_OLD_K3S_VER=${CKPT_OLD_K3S_VER}
CKPT_TARGET_K3S_VER=${CKPT_TARGET_K3S_VER}
CKPT_K3S_PREV_SHA256=${CKPT_K3S_PREV_SHA256}
CKPT_MASTER_STATE_SHA256=${CKPT_MASTER_STATE_SHA256}
CKPT_MASTER_UPGRADED=${CKPT_MASTER_UPGRADED}
CKPT_UPGRADED_WORKERS=${CKPT_UPGRADED_WORKERS}
CKPT_OLD_TRAEFIK_TAG=${CKPT_OLD_TRAEFIK_TAG}
CKPT_TARGET_TRAEFIK_TAG=${CKPT_TARGET_TRAEFIK_TAG}
CKPT_TRAEFIK_UPGRADED=${CKPT_TRAEFIK_UPGRADED}
CKPT_REPO_TRAEFIK_SYNCED=${CKPT_REPO_TRAEFIK_SYNCED}
CKPT_OLD_MS_VER=${CKPT_OLD_MS_VER}
CKPT_TARGET_MS_VER=${CKPT_TARGET_MS_VER}
CKPT_MS_UPGRADED=${CKPT_MS_UPGRADED}
CKPT_REPO_MS_SYNCED=${CKPT_REPO_MS_SYNCED}
CKPT_OLD_KUBECTL_VER=${CKPT_OLD_KUBECTL_VER}
CKPT_TARGET_KUBECTL_VER=${CKPT_TARGET_KUBECTL_VER}
CKPT_KUBECTL_UPGRADED=${CKPT_KUBECTL_UPGRADED}
CKPT_KUBECTL_PATH=${CKPT_KUBECTL_PATH}
EOF
        chmod 0600 "$tmp_file"
        mv -f "$tmp_file" "${CKPT_DIR}/checkpoint.env"
    )
}

validate_ckpt_value() {
    local key="$1" val="$2"
    [ -z "$val" ] && return 0
    case "$key" in
        CKPT_RUN_TS)
            [[ "$val" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "Invalid CKPT_RUN_TS '${val}' in checkpoint.env."
            ;;
        CKPT_*_SHA256)
            [[ "$val" =~ ^[0-9a-fA-F]{64}$ ]] || die "Invalid SHA-256 '${val}' for ${key} in checkpoint.env."
            ;;
        CKPT_*_UPGRADED|CKPT_REPO_*_SYNCED)
            [[ "$val" =~ ^[01]$ ]] || die "Invalid flag '${val}' for ${key} in checkpoint.env."
            ;;
        CKPT_UPGRADED_WORKERS)
            [[ "$val" =~ ^[A-Za-z0-9._,-]+$ ]] || die "Invalid worker list '${val}' in checkpoint.env."
            ;;
        CKPT_KUBECTL_PATH)
            [[ "$val" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "Invalid kubectl path '${val}' in checkpoint.env."
            ;;
        *)
            [[ "$val" =~ ^[A-Za-z0-9._+-]+$ ]] || die "Invalid value '${val}' for ${key} in checkpoint.env."
            ;;
    esac
}

load_checkpoint_env() {
    local env_file="$1"
    [ -f "$env_file" ] || die "Checkpoint metadata not found: ${env_file}"
    [ ! -L "$env_file" ] || die "Refusing to load symlinked checkpoint file: ${env_file}"
    [ -O "$env_file" ] || die "Refusing to load checkpoint file not owned by current user: ${env_file}"

    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        [[ "$line" == \#* ]] && continue
        key="${line%%=*}"
        val="${line#*=}"
        case "$key" in
            CKPT_RUN_TS) validate_ckpt_value "$key" "$val"; CKPT_RUN_TS="$val" ;;
            CKPT_OLD_K3S_VER) validate_ckpt_value "$key" "$val"; CKPT_OLD_K3S_VER="$val" ;;
            CKPT_TARGET_K3S_VER) validate_ckpt_value "$key" "$val"; CKPT_TARGET_K3S_VER="$val" ;;
            CKPT_K3S_PREV_SHA256) validate_ckpt_value "$key" "$val"; CKPT_K3S_PREV_SHA256="$val" ;;
            CKPT_MASTER_STATE_SHA256) validate_ckpt_value "$key" "$val"; CKPT_MASTER_STATE_SHA256="$val" ;;
            CKPT_MASTER_UPGRADED) validate_ckpt_value "$key" "$val"; CKPT_MASTER_UPGRADED="$val" ;;
            CKPT_UPGRADED_WORKERS) validate_ckpt_value "$key" "$val"; CKPT_UPGRADED_WORKERS="$val" ;;
            CKPT_OLD_TRAEFIK_TAG) validate_ckpt_value "$key" "$val"; CKPT_OLD_TRAEFIK_TAG="$val" ;;
            CKPT_TARGET_TRAEFIK_TAG) validate_ckpt_value "$key" "$val"; CKPT_TARGET_TRAEFIK_TAG="$val" ;;
            CKPT_TRAEFIK_UPGRADED) validate_ckpt_value "$key" "$val"; CKPT_TRAEFIK_UPGRADED="$val" ;;
            CKPT_REPO_TRAEFIK_SYNCED) validate_ckpt_value "$key" "$val"; CKPT_REPO_TRAEFIK_SYNCED="$val" ;;
            CKPT_OLD_MS_VER) validate_ckpt_value "$key" "$val"; CKPT_OLD_MS_VER="$val" ;;
            CKPT_TARGET_MS_VER) validate_ckpt_value "$key" "$val"; CKPT_TARGET_MS_VER="$val" ;;
            CKPT_MS_UPGRADED) validate_ckpt_value "$key" "$val"; CKPT_MS_UPGRADED="$val" ;;
            CKPT_REPO_MS_SYNCED) validate_ckpt_value "$key" "$val"; CKPT_REPO_MS_SYNCED="$val" ;;
            CKPT_OLD_KUBECTL_VER) validate_ckpt_value "$key" "$val"; CKPT_OLD_KUBECTL_VER="$val" ;;
            CKPT_TARGET_KUBECTL_VER) validate_ckpt_value "$key" "$val"; CKPT_TARGET_KUBECTL_VER="$val" ;;
            CKPT_KUBECTL_UPGRADED) validate_ckpt_value "$key" "$val"; CKPT_KUBECTL_UPGRADED="$val" ;;
            CKPT_KUBECTL_PATH) validate_ckpt_value "$key" "$val"; CKPT_KUBECTL_PATH="$val" ;;
            *) warn "Ignoring unknown key '${key}' in ${env_file}" ;;
        esac
    done < "$env_file"

    [[ "$CKPT_RUN_TS" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "Missing or invalid CKPT_RUN_TS in ${env_file}."
}

append_upgraded_worker() {
    local w="$1"
    if [ -z "$CKPT_UPGRADED_WORKERS" ]; then
        CKPT_UPGRADED_WORKERS="$w"
    else
        case ",${CKPT_UPGRADED_WORKERS}," in
            *",${w},"*) ;;
            *) CKPT_UPGRADED_WORKERS="${CKPT_UPGRADED_WORKERS},${w}" ;;
        esac
    fi
}

remove_upgraded_worker() {
    local target="$1"
    local out="" item
    local items=()
    IFS=',' read -r -a items <<< "$CKPT_UPGRADED_WORKERS"
    for item in ${items[@]+"${items[@]}"}; do
        [ -z "$item" ] && continue
        [ "$item" = "$target" ] && continue
        out="${out:+${out},}${item}"
    done
    CKPT_UPGRADED_WORKERS="$out"
}

prune_local_backups() {
    # Keep (MAX_BACKUPS - 1) prior backups alongside active keep_dir -> MAX_BACKUPS total
    local keep_dir="${1:-}"
    local keep_prior=$((MAX_BACKUPS - 1))
    [ "$keep_prior" -lt 0 ] && keep_prior=0
    local dirs=()
    local d
    for d in "${BACKUP_ROOT}"/20*; do
        [ -d "$d" ] || continue
        [ "$d" = "$keep_dir" ] && continue
        dirs+=("$d")
    done
    local count="${#dirs[@]}"
    if [ "$count" -le "$keep_prior" ]; then
        return 0
    fi
    local to_remove=$((count - keep_prior))
    local i
    for (( i = 0; i < to_remove; i++ )); do
        rm -rf "${dirs[$i]}"
    done
}

prune_remote_backups() {
    # Keep (MAX_BACKUPS - 1) prior backups alongside active keep_ts -> MAX_BACKUPS total
    local user="$1" host="$2" keep_ts="${3:-}"
    local keep_prior=$((MAX_BACKUPS - 1))
    [ "$keep_prior" -lt 0 ] && keep_prior=0
    ssh_run_stdin "$user" "$host" "sudo bash -s" <<EOF
set -euo pipefail
[ -d "${REMOTE_BACKUP_ROOT}" ] || exit 0
shopt -s nullglob
dirs=(${REMOTE_BACKUP_ROOT}/20*)
filtered=()
for d in "\${dirs[@]}"; do
    [ -d "\$d" ] || continue
    [ "\$(basename "\$d")" = "${keep_ts}" ] && continue
    filtered+=("\$d")
done
count="\${#filtered[@]}"
if [ "\$count" -gt "${keep_prior}" ]; then
    to_remove=\$((count - ${keep_prior}))
    for (( i = 0; i < to_remove; i++ )); do
        rm -rf "\${filtered[\$i]}"
    done
fi
EOF
}

# ---------------------------------------------------------------------------
# Version Discovery & Semver Helpers (Python3 stdlib via -c, zero double-stdin!)
# ---------------------------------------------------------------------------
k3s_ver_cmp() {
    python3 -c '
import re, sys

def parse(v):
    m = re.match(r"^v?(\d+)\.(\d+)\.(\d+)(?:\+k3s(\d+))?$", v.strip())
    if not m:
        raise SystemExit(2)
    return tuple(int(x or 0) for x in m.groups())

a, b = parse(sys.argv[1]), parse(sys.argv[2])
print(-1 if a < b else (1 if a > b else 0))
' "$1" "$2"
}

semver_major() {
    python3 -c '
import re, sys
m = re.match(r"^v?(\d+)\.", sys.argv[1].strip())
if not m:
    raise SystemExit(1)
print(int(m.group(1)))
' "$1"
}

semver_minor() {
    python3 -c '
import re, sys
m = re.match(r"^v?(\d+)\.(\d+)\.(\d+)", sys.argv[1].strip())
if not m:
    raise SystemExit(1)
print(int(m.group(2)))
' "$1"
}

is_major_jump() {
    local cur="$1" tgt="$2"
    local cm tm
    cm="$(semver_major "$cur" 2>/dev/null || true)"
    tm="$(semver_major "$tgt" 2>/dev/null || true)"
    [ -n "$cm" ] && [ -n "$tm" ] && [ "$tm" -gt "$cm" ]
}

enumerate_git_tags() {
    local repo_url="$1"
    shift
    if ! command -v git >/dev/null 2>&1; then
        if [ "$GIT_WARNED" -eq 0 ]; then
            warn "'git' not found in PATH; intermediate version enumeration unavailable (showing latest eligible only)."
            GIT_WARNED=1
        fi
        return 0
    fi
    local timeout_prefix=()
    command -v timeout >/dev/null 2>&1 && timeout_prefix=(timeout 15)
    GIT_TERMINAL_PROMPT=0 ${timeout_prefix[@]+"${timeout_prefix[@]}"} git -c protocol.version=2 ls-remote --tags --refs "$repo_url" "$@" 2>/dev/null \
        | awk -F'refs/tags/' 'NF >= 2 {print $2}' || true
}

filter_versions_in_range() {
    # mode: k3s | semver | kubectl
    # args: mode cur_ver ceiling_ver [eff_minor]
    python3 -c '
import re, sys

mode = sys.argv[1]
cur = sys.argv[2].strip()
ceil = sys.argv[3].strip()
eff_minor = int(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4] else None

if mode == "k3s":
    pat = re.compile(r"^v(\d+)\.(\d+)\.(\d+)\+k3s(\d+)$")
    def key(v):
        m = pat.match(v)
        return tuple(int(x) for x in m.groups()) if m else None
elif mode == "kubectl":
    pat = re.compile(r"^v(1)\.(\d+)\.(\d+)$")
    def key(v):
        m = pat.match(v)
        return tuple(int(x) for x in m.groups()) if m else None
else:
    pat = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
    def key(v):
        m = pat.match(v)
        return tuple(int(x) for x in m.groups()) if m else None

ck = key(ceil)
if ck is None:
    print(ceil)
    raise SystemExit(0)

# Parse cur (including floating vX.Y for Traefik)
cur_k = key(cur)
inclusive_lower = False
if cur_k is None and mode == "semver":
    mf = re.match(r"^v(\d+)\.(\d+)$", cur)
    if mf:
        cur_k = (int(mf.group(1)), int(mf.group(2)), 0)
        inclusive_lower = True

raw_tags = [line.strip() for line in sys.stdin if line.strip()]
seen = {}

# Special case: kubectl ahead of cluster minor (cur > ceiling) -> offer tags in eff_minor up to ceiling
if mode == "kubectl" and cur_k is not None and cur_k > ck:
    for t in raw_tags:
        tk = key(t)
        if tk is None:
            continue
        if eff_minor is not None and tk[1] != eff_minor:
            continue
        if tk <= ck:
            seen[tk] = t
    seen[ck] = ceil
elif cur_k is None:
    # Non-semver live tag (e.g., latest or v3) -> offer ceiling directly
    seen[ck] = ceil
else:
    for t in raw_tags:
        tk = key(t)
        if tk is None:
            continue
        if mode == "kubectl" and eff_minor is not None and abs(tk[1] - eff_minor) > 1:
            continue
        lower_ok = (tk >= cur_k) if inclusive_lower else (tk > cur_k)
        if lower_ok and tk <= ck:
            seen[tk] = t
    # Always ensure ceiling is included (covers worker-skew repair where cur == ceiling, or git fallback)
    if (cur_k == ck) or (inclusive_lower and ck >= cur_k) or (ck > cur_k):
        seen[ck] = ceil

for k in sorted(seen):
    print(seen[k])
' "$@"
}

parse_k3s_channel_json() {
    local channel="$1"
    python3 -c '
import json, re, sys

channel = sys.argv[1]
payload = json.load(sys.stdin)
for item in payload.get("data", []):
    if item.get("name") == channel:
        ver = item.get("latest", "").strip()
        if re.match(r"^v1\.\d+\.\d+\+k3s\d+$", ver):
            print(ver)
            raise SystemExit(0)
raise SystemExit(1)
' "$channel"
}

discover_k3s_channel() {
    local channel="$1"
    local json
    json="$(curl -fsSL --connect-timeout 10 --max-time 30 \
        -H 'Accept: application/json' \
        "https://update.k3s.io/v1-release/channels")"
    parse_k3s_channel_json "$channel" <<<"$json"
}

parse_traefik_atom_xml() {
    python3 -c '
import re, sys, xml.etree.ElementTree as ET

root = ET.fromstring(sys.stdin.read())
ns = {"a": "http://www.w3.org/2005/Atom"}
best = None
for entry in root.findall("a:entry", ns):
    candidates = []
    title = entry.find("a:title", ns)
    if title is not None and title.text:
        candidates.append(title.text.strip())
    link = entry.find("a:link", ns)
    if link is not None and link.attrib.get("href"):
        candidates.append(link.attrib["href"].rstrip("/").split("/")[-1])
    for cand in candidates:
        m = re.match(r"^v(\d+)\.(\d+)\.(\d+)$", cand)
        if m:
            key = tuple(int(x) for x in m.groups())
            if best is None or key > best[0]:
                best = (key, cand)
if best:
    print(best[1])
    raise SystemExit(0)
raise SystemExit(1)
'
}

discover_traefik_latest() {
    local headers=""
    if headers="$(curl -fsSI --connect-timeout 10 --max-time 30 \
        "https://github.com/traefik/traefik/releases/latest" 2>/dev/null)"; then
        local tag
        if tag="$(parse_github_redirect_tag <<<"$headers")"; then
            printf '%s\n' "$tag"
            return 0
        fi
    fi

    local atom
    atom="$(curl -fsSL --connect-timeout 10 --max-time 30 \
        "https://github.com/traefik/traefik/releases.atom")"
    parse_traefik_atom_xml <<<"$atom"
}

parse_github_redirect_tag() {
    python3 -c '
import re, sys
for line in sys.stdin:
    if line.lower().startswith("location:"):
        tag = line.split(":", 1)[1].strip().rstrip("/").split("/")[-1]
        if re.match(r"^v\d+\.\d+\.\d+$", tag):
            print(tag)
            raise SystemExit(0)
raise SystemExit(1)
'
}

parse_ms_atom_xml() {
    python3 -c '
import re, sys, xml.etree.ElementTree as ET

root = ET.fromstring(sys.stdin.read())
ns = {"a": "http://www.w3.org/2005/Atom"}
best = None
for entry in root.findall("a:entry", ns):
    link = entry.find("a:link", ns)
    if link is None or not link.attrib.get("href"):
        continue
    tag = link.attrib["href"].rstrip("/").split("/")[-1]
    m = re.match(r"^v(\d+)\.(\d+)\.(\d+)$", tag)
    if m:
        key = tuple(int(x) for x in m.groups())
        if best is None or key > best[0]:
            best = (key, tag)
if best:
    print(best[1])
    raise SystemExit(0)
raise SystemExit(1)
'
}

discover_metrics_server() {
    local headers=""
    if headers="$(curl -fsSI --connect-timeout 10 --max-time 30 \
        "https://github.com/kubernetes-sigs/metrics-server/releases/latest" 2>/dev/null)"; then
        local tag
        if tag="$(parse_github_redirect_tag <<<"$headers")"; then
            printf '%s\n' "$tag"
            return 0
        fi
    fi

    local atom
    atom="$(curl -fsSL --connect-timeout 10 --max-time 30 \
        "https://github.com/kubernetes-sigs/metrics-server/releases.atom")"
    parse_ms_atom_xml <<<"$atom"
}

discover_kubectl_for_minor() {
    local minor="$1"
    local ver
    ver="$(curl -fsSL --connect-timeout 10 --max-time 30 \
        "https://dl.k8s.io/release/stable-1.${minor}.txt" | tr -d '[:space:]')"
    if [[ ! "$ver" =~ ^v1\.[0-9]+\.[0-9]+$ ]]; then
        die "Unexpected kubectl version '${ver}' from stable-1.${minor}.txt."
    fi
    printf '%s\n' "$ver"
}

parse_kubectl_client_version_json() {
    python3 -c '
import json, sys
data = json.load(sys.stdin)
ver = data.get("clientVersion", {}).get("gitVersion", "").strip()
if not ver:
    raise SystemExit(1)
print(ver)
'
}

validate_nodes_json() {
    python3 -c '
import json, sys

expected = sys.argv[1:]
data = json.load(sys.stdin)
by_name = {item["metadata"]["name"]: item for item in data.get("items", [])}
errors = []
for name in expected:
    node = by_name.get(name)
    if not node:
        errors.append(f"Worker node {name} not found in kubectl get nodes")
        continue
    if node.get("spec", {}).get("unschedulable"):
        errors.append(f"Worker node {name} is already cordoned (SchedulingDisabled)")
    ready = any(
        cond.get("type") == "Ready" and cond.get("status") == "True"
        for cond in node.get("status", {}).get("conditions", [])
    )
    if not ready:
        errors.append(f"Worker node {name} is not Ready")
if errors:
    for e in errors:
        print(f"ERROR: {e}", file=sys.stderr)
    raise SystemExit(1)
' "$@"
}

find_blocking_pdbs_json() {
    python3 -c '
import json, sys
data = json.load(sys.stdin)
for item in data.get("items", []):
    st = item.get("status", {})
    healthy = st.get("currentHealthy", 0)
    if st.get("disruptionsAllowed", 1) == 0 and healthy > 0:
        ns = item["metadata"].get("namespace", "default")
        name = item["metadata"].get("name", "unknown")
        print(f"{ns}/{name} (currentHealthy={healthy}, disruptionsAllowed=0)")
'
}

check_worker_ready_json() {
    local expected_ver="$1"
    python3 -c '
import json, sys
exp = sys.argv[1]
node = json.load(sys.stdin)
ver = node.get("status", {}).get("nodeInfo", {}).get("kubeletVersion", "")
ready = any(
    c.get("type") == "Ready" and c.get("status") == "True"
    for c in node.get("status", {}).get("conditions", [])
)
raise SystemExit(0 if (ready and ver == exp) else 1)
' "$expected_ver"
}

k3s_asset_names_for_arch() {
    case "$1" in
        aarch64|arm64)
            K3S_ARCH="arm64"
            K3S_BIN_NAME="k3s-arm64"
            K3S_SHA_NAME="sha256sum-arm64.txt"
            ;;
        x86_64|amd64)
            K3S_ARCH="amd64"
            K3S_BIN_NAME="k3s"
            K3S_SHA_NAME="sha256sum-amd64.txt"
            ;;
        armv7l|armhf)
            K3S_ARCH="armhf"
            K3S_BIN_NAME="k3s-armhf"
            K3S_SHA_NAME="sha256sum-arm.txt"
            ;;
        *)
            die "Unsupported Raspberry Pi / K3s architecture '${1}'."
            ;;
    esac
}

detect_local_arch() {
    case "$(uname -m)" in
        x86_64|amd64) LOCAL_ARCH="amd64" ;;
        aarch64|arm64) LOCAL_ARCH="arm64" ;;
        armv7l|armhf) LOCAL_ARCH="arm" ;;
        *) die "Unsupported workstation architecture '$(uname -m)'." ;;
    esac
}

# ---------------------------------------------------------------------------
# Staged Manifest Image Helper (Never modifies tracked repo files)
# ---------------------------------------------------------------------------
update_traefik_manifest_file() {
    local src="$1" dst="$2" new_tag="$3"
    python3 -c '
import pathlib, re, sys

src, dst, tag = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
text = src.read_text()
pattern = re.compile(r"(^\s*image:\s*docker\.io/library/traefik:)([^\s]+)", re.MULTILINE)
new_text, count = pattern.subn(rf"\g<1>{tag}", text)
if count != 1:
    raise SystemExit(f"Expected exactly 1 traefik image line in {src}, matched {count}")
dst.write_text(new_text)
' "$src" "$dst" "$new_tag"
}

# ---------------------------------------------------------------------------
# Pre-Flight Checks & Live Cluster Inspection
# ---------------------------------------------------------------------------
check_local_tools() {
    local req=(ssh scp curl sha256sum awk tar python3 flock)
    local t
    for t in "${req[@]}"; do
        command -v "$t" >/dev/null 2>&1 || die "Required local tool '${t}' is not installed."
    done

    if [ "$ROLLBACK_MODE" -eq 0 ] && [ "$DO_KUBECTL" -eq 1 ]; then
        KUBECTL_BIN_PATH="$(command -v kubectl || true)"
        if [ -z "$KUBECTL_BIN_PATH" ]; then
            die "kubectl not found in PATH. Install it (see k3s/README.md) or pass --skip kubectl."
        fi
    fi
}

verify_ssh_reachability_list() {
    local names=("$@")
    local count="${#names[@]}"
    [ "$count" -eq 0 ] && return 0

    local check_dir
    check_dir="$(mktemp -d /tmp/k3s-sshcheck-XXXXXXXX)"
    local pids=()
    local i
    for (( i = 0; i < count; i += 3 )); do
        local n="${names[$i]}" h="${names[$((i+1))]}" u="${names[$((i+2))]}"
        (
            if ssh_run "$u" "$h" "true" >/dev/null 2>&1; then
                exit 0
            fi
            printf '%s (%s@%s)\n' "$n" "$u" "$h" > "${check_dir}/${i}.err"
            exit 1
        ) &
        pids+=($!)
    done

    local failed=0
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then
            failed=$((failed + 1))
        fi
    done

    if [ "$failed" -gt 0 ]; then
        local errf
        for errf in "${check_dir}"/*.err; do
            [ -f "$errf" ] || continue
            warn "Node UNREACHABLE over SSH: $(cat "$errf")"
        done
        rm -rf "$check_dir"
        die "${failed} target node(s) unreachable over SSH. Ensure ssh-agent keys are loaded and Pis are online."
    fi
    rm -rf "$check_dir"
}

preflight_nodes_and_cluster() {
    log "Running pre-flight checks across master (${MASTER_NAME}) and ${#WORKER_NAMES[@]} worker(s)..."

    local probe_dir
    probe_dir="$(mktemp -d /tmp/k3s-preflight-XXXXXXXX)"
    local pids=()
    local all_names=("$MASTER_NAME" ${WORKER_NAMES[@]+"${WORKER_NAMES[@]}"})
    local all_hosts=("$MASTER_HOST" ${WORKER_HOSTS[@]+"${WORKER_HOSTS[@]}"})
    local all_users=("$MASTER_USER" ${WORKER_USERS[@]+"${WORKER_USERS[@]}"})

    local remote_probe='
set -euo pipefail
arch="$(uname -m)"
avail_mb="$(df -BM --output=avail / | awk "NR==2 {gsub(/[^0-9]/, \"\"); print}")"
use_pct="$(df --output=pcent / | awk "NR==2 {gsub(/[^0-9]/, \"\"); print}")"
k3s_ver="$(k3s --version 2>/dev/null | awk "NR==1 {print \$3}" || echo "MISSING")"
node_name=""
if [ -r /etc/rancher/k3s/config.yaml ]; then
    node_name="$(awk -F: "/^[[:space:]]*node-name[[:space:]]*:/ {v=\$2; gsub(/[\"'\''[:space:]]/, \"\", v); print v; exit}" /etc/rancher/k3s/config.yaml)"
fi
if [ -z "$node_name" ]; then
    node_name="$(hostname -s)"
fi
node_name="$(printf "%s" "$node_name" | tr "[:upper:]" "[:lower:]")"
zram_active="0"
if swapon --show=NAME --noheadings 2>/dev/null | grep -q "^/dev/zram"; then
    zram_active="1"
fi
printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$arch" "$avail_mb" "$use_pct" "$k3s_ver" "$node_name" "$zram_active"
'

    local i
    for i in "${!all_names[@]}"; do
        (
            set +e
            out="$(ssh_run "${all_users[$i]}" "${all_hosts[$i]}" "$remote_probe" 2>/dev/null)"
            rc=$?
            out="${out##*$'\n'}"
            if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
                printf '%s\n' "$out" > "${probe_dir}/${i}.ok"
                exit 0
            fi
            exit 1
        ) &
        pids+=($!)
    done

    local unreachable=0
    for i in "${!pids[@]}"; do
        if ! wait "${pids[$i]}"; then
            warn "Node ${all_names[$i]} (${all_users[$i]}@${all_hosts[$i]}) is UNREACHABLE over SSH."
            unreachable=$((unreachable + 1))
        fi
    done
    if [ "$unreachable" -gt 0 ]; then
        rm -rf "$probe_dir"
        die "${unreachable} node(s) unreachable over SSH. Ensure ssh-agent keys are loaded and all Pis are online."
    fi

    # Parse master probe (index 0)
    local m_arch m_avail m_pct m_ver m_node m_zram
    IFS=$'\t' read -r m_arch m_avail m_pct m_ver m_node m_zram < "${probe_dir}/0.ok"
    [ "$m_ver" != "MISSING" ] || { rm -rf "$probe_dir"; die "k3s binary not found on master ${MASTER_NAME}."; }
    CUR_K3S_VER="$m_ver"
    k3s_asset_names_for_arch "$m_arch"

    if [ "$DO_K3S" -eq 1 ]; then
        if [ "$m_avail" -lt 600 ] || [ "$m_pct" -ge 85 ]; then
            rm -rf "$probe_dir"
            die "Insufficient free disk on master ${MASTER_NAME}: ${m_avail} MiB free (${m_pct}% used). Need >= 600 MiB free and < 85% used."
        fi
        if [ "$m_zram" != "1" ]; then
            warn "zram0 swap is NOT active on control plane ${MASTER_NAME} (recommended on 1 GB Pi 3B to avoid restart OOM)."
        fi
    fi

    # Parse worker probes (indices 1..N)
    WORKER_K8S_NAMES=()
    WORKER_CUR_VERS=()
    WORKER_IS_INFRA=()
    local infra_lookup=" "
    local inf
    for inf in ${INFRA_NAMES[@]+"${INFRA_NAMES[@]}"}; do
        infra_lookup+="${inf} "
    done

    for i in "${!WORKER_NAMES[@]}"; do
        local pidx=$((i + 1))
        local w_arch w_avail w_pct w_ver w_node w_zram
        IFS=$'\t' read -r w_arch w_avail w_pct w_ver w_node w_zram < "${probe_dir}/${pidx}.ok"
        if [ "$w_ver" = "MISSING" ]; then
            rm -rf "$probe_dir"
            die "k3s binary not found on worker ${WORKER_NAMES[$i]}."
        fi
        if [ "$DO_K3S" -eq 1 ] && [ "$w_arch" != "$m_arch" ]; then
            rm -rf "$probe_dir"
            die "Mixed node architectures (${MASTER_NAME}=${m_arch}, ${WORKER_NAMES[$i]}=${w_arch}) are not supported by single-binary staging."
        fi

        local is_infra=0
        if [[ "$infra_lookup" == *" ${WORKER_NAMES[$i]} "* ]]; then
            is_infra=1
        fi

        # Scope disk check to nodes that will actually be written to (don't block --only kubectl)
        if [ "$DO_K3S" -eq 1 ] || { [ "$is_infra" -eq 1 ] && { [ "$DO_TRAEFIK" -eq 1 ] || [ "$DO_MS" -eq 1 ]; }; }; then
            if [ "$w_avail" -lt 600 ] || [ "$w_pct" -ge 85 ]; then
                rm -rf "$probe_dir"
                die "Insufficient free disk on worker ${WORKER_NAMES[$i]}: ${w_avail} MiB free (${w_pct}% used). Need >= 600 MiB free and < 85% used."
            fi
        fi

        WORKER_K8S_NAMES+=("$w_node")
        WORKER_CUR_VERS+=("$w_ver")
        WORKER_IS_INFRA+=("$is_infra")
    done
    rm -rf "$probe_dir"

    # 2. Master K3s service & API /readyz
    if ! master_ssh "sudo systemctl is-active --quiet k3s"; then
        die "k3s.service is not active on master ${MASTER_NAME}."
    fi
    local readyz
    readyz="$(master_ssh "sudo k3s kubectl get --raw=/readyz 2>/dev/null" | tr -d '[:space:]')"
    if [ "$readyz" != "ok" ]; then
        die "Master API server /readyz returned '${readyz}' (expected 'ok')."
    fi

    # 3. Verify every worker node exists in K8s, is Ready, and not SchedulingDisabled
    if [ "$DO_K3S" -eq 1 ] || [ "$DO_TRAEFIK" -eq 1 ] || [ "$DO_MS" -eq 1 ]; then
        local nodes_json
        nodes_json="$(master_ssh "sudo k3s kubectl get nodes -o json")"
        validate_nodes_json ${WORKER_K8S_NAMES[@]+"${WORKER_K8S_NAMES[@]}"} <<<"$nodes_json"
    fi

    # 4. PDB deadlock pre-check (if upgrading K3s and draining workers)
    if [ "$DO_K3S" -eq 1 ] && [ "${#WORKER_NAMES[@]}" -gt 0 ]; then
        local pdb_json blocking_pdbs
        pdb_json="$(master_ssh "sudo k3s kubectl get pdb -A -o json 2>/dev/null || echo '{\"items\":[]}'")"
        blocking_pdbs="$(find_blocking_pdbs_json <<<"$pdb_json")"
        if [ -n "$blocking_pdbs" ]; then
            warn "Blocking PodDisruptionBudget(s) detected (would deadlock 'kubectl drain'):"
            printf '  - %s\n' "$blocking_pdbs" >&2
            die "Resolve or temporarily relax the blocking PDB(s) above before draining workers."
        fi
    fi

    # 5. Live infra versions (strip optional @sha256:... digest before parsing :tag)
    if [ "$DO_TRAEFIK" -eq 1 ]; then
        local t_img
        t_img="$(master_ssh "sudo k3s kubectl get deployment traefik -n traefik -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null" || true)"
        t_img="${t_img%%@*}"
        if [ -z "$t_img" ]; then
            CUR_TRAEFIK_TAG="not-installed"
        else
            CUR_TRAEFIK_TAG="${t_img##*:}"
        fi
    fi

    if [ "$DO_MS" -eq 1 ]; then
        local ms_img
        ms_img="$(master_ssh "sudo k3s kubectl get deployment metrics-server -n kube-system -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null" || true)"
        ms_img="${ms_img%%@*}"
        if [ -z "$ms_img" ]; then
            CUR_MS_VER="not-installed"
        else
            CUR_MS_VER="${ms_img##*:}"
        fi
    fi

    # 6. Local kubectl version (JSON, never brittle text regex)
    if [ "$DO_KUBECTL" -eq 1 ]; then
        detect_local_arch
        local k_json
        k_json="$("$KUBECTL_BIN_PATH" version --client -o json)"
        CUR_KUBECTL_VER="$(parse_kubectl_client_version_json <<<"$k_json")"
    fi
}

# ---------------------------------------------------------------------------
# Resolve Target Versions, Enumerate Candidates & Enforce Skew Rules
# ---------------------------------------------------------------------------
recompute_k3s_flags_for_target() {
    local target="$1"
    local cur_minor
    cur_minor="$(semver_minor "$CUR_K3S_VER")"

    if [ "$K3S_ACTION" = "skipped" ] || [ -z "$target" ] || [ "$target" = "-" ]; then
        K3S_MASTER_NEEDS_UPDATE=0
        K3S_ANY_WORKER_NEEDS_UPDATE=0
        EFFECTIVE_CLUSTER_MINOR="$cur_minor"
        return 0
    fi

    local cmp
    cmp="$(k3s_ver_cmp "$CUR_K3S_VER" "$target")"
    if [ "$cmp" -gt 0 ]; then
        die "Refusing K3s patch downgrade (${CUR_K3S_VER} -> ${target}). Use '$0 --rollback' to revert from a checkpoint."
    fi

    K3S_MASTER_NEEDS_UPDATE=0
    [ "$cmp" -lt 0 ] && K3S_MASTER_NEEDS_UPDATE=1

    K3S_ANY_WORKER_NEEDS_UPDATE=0
    local i
    for i in "${!WORKER_NAMES[@]}"; do
        local wcmp
        wcmp="$(k3s_ver_cmp "${WORKER_CUR_VERS[$i]}" "$target")"
        if [ "$wcmp" -gt 0 ]; then
            die "Worker ${WORKER_NAMES[$i]} (${WORKER_CUR_VERS[$i]}) is newer than target ${target}."
        elif [ "$wcmp" -lt 0 ]; then
            K3S_ANY_WORKER_NEEDS_UPDATE=1
        fi
    done

    if [ "$K3S_MASTER_NEEDS_UPDATE" -eq 1 ] || [ "$K3S_ANY_WORKER_NEEDS_UPDATE" -eq 1 ]; then
        K3S_ACTION="upgrade"
        EFFECTIVE_CLUSTER_MINOR="$(semver_minor "$target")"
    else
        K3S_ACTION="up-to-date"
        EFFECTIVE_CLUSTER_MINOR="$cur_minor"
    fi
}

resolve_kubectl_for_effective_minor() {
    local eff_minor="$1"
    KUBECTL_CANDIDATES=()
    KUBECTL_NOTES=""

    if [ "$DO_KUBECTL" -ne 1 ]; then
        CUR_KUBECTL_VER="-"
        TARGET_KUBECTL_VER="-"
        KUBECTL_ACTION="skipped"
        return 0
    fi

    if [ -n "$PIN_KUBECTL_VER" ]; then
        TARGET_KUBECTL_VER="$PIN_KUBECTL_VER"
    else
        TARGET_KUBECTL_VER="$(discover_kubectl_for_minor "$eff_minor")"
    fi

    local k_target_minor
    k_target_minor="$(semver_minor "$TARGET_KUBECTL_VER")"
    local diff=$((k_target_minor - eff_minor))
    if [ "$diff" -lt -1 ] || [ "$diff" -gt 1 ]; then
        die "kubectl ${TARGET_KUBECTL_VER} violates Kubernetes +-1 minor skew policy against cluster minor 1.${eff_minor}."
    fi

    if [ "$CUR_KUBECTL_VER" = "$TARGET_KUBECTL_VER" ]; then
        KUBECTL_ACTION="up-to-date"
        return 0
    fi

    KUBECTL_ACTION="upgrade"
    local k_cur_minor kcmp
    k_cur_minor="$(semver_minor "$CUR_KUBECTL_VER")"
    kcmp="$(k3s_ver_cmp "$CUR_KUBECTL_VER" "$TARGET_KUBECTL_VER")"
    if [ "$kcmp" -gt 0 ]; then
        KUBECTL_NOTES="align to cluster 1.${eff_minor} (linux/${LOCAL_ARCH})"
    else
        KUBECTL_NOTES="matches cluster 1.${eff_minor} (linux/${LOCAL_ARCH})"
    fi

    if [ -n "$PIN_KUBECTL_VER" ]; then
        KUBECTL_CANDIDATES=("$TARGET_KUBECTL_VER")
        return 0
    fi

    # Enumerate eligible stable kubectl tags via Protocol-v2 git ls-remote
    local prefixes=()
    if [ "$kcmp" -gt 0 ]; then
        prefixes=("refs/tags/v1.${eff_minor}.*")
    else
        local min_m="$k_cur_minor"
        [ "$min_m" -lt $((eff_minor - 1)) ] && min_m=$((eff_minor - 1))
        local max_m="$k_target_minor"
        [ "$max_m" -gt $((eff_minor + 1)) ] && max_m=$((eff_minor + 1))
        local m
        for (( m = min_m; m <= max_m; m++ )); do
            prefixes+=("refs/tags/v1.${m}.*")
        done
    fi

    local raw_tags=""
    raw_tags="$(enumerate_git_tags "https://github.com/kubernetes/kubernetes.git" "${prefixes[@]}")"
    mapfile -t KUBECTL_CANDIDATES < <(filter_versions_in_range "kubectl" "$CUR_KUBECTL_VER" "$TARGET_KUBECTL_VER" "$eff_minor" <<<"$raw_tags")
    if [ "${#KUBECTL_CANDIDATES[@]}" -eq 0 ]; then
        KUBECTL_CANDIDATES=("$TARGET_KUBECTL_VER")
    fi
}

resolve_targets() {
    log "Discovering target versions and enumerating eligible stable releases..."

    local cur_minor
    cur_minor="$(semver_minor "$CUR_K3S_VER")"
    EFFECTIVE_CLUSTER_MINOR="$cur_minor"
    K3S_CANDIDATES=()
    TRAEFIK_CANDIDATES=()
    MS_CANDIDATES=()
    KUBECTL_CANDIDATES=()

    # --- K3s ---
    if [ "$DO_K3S" -eq 1 ]; then
        local raw_target=""
        if [ -n "$PIN_K3S_VER" ]; then
            raw_target="$PIN_K3S_VER"
        else
            raw_target="$(discover_k3s_channel "$K3S_CHANNEL")" \
                || die "Failed to query K3s channel '${K3S_CHANNEL}' from update.k3s.io."
        fi

        local raw_minor
        raw_minor="$(semver_minor "$raw_target")"

        if [ "$raw_minor" -lt "$cur_minor" ]; then
            die "Refusing K3s minor downgrade (${CUR_K3S_VER} -> ${raw_target}). Use '$0 --rollback' to revert from a checkpoint."
        elif [ "$raw_minor" -gt $((cur_minor + 1)) ]; then
            if [ -n "$PIN_K3S_VER" ]; then
                die "Kubernetes forbids skipping minor versions (${CUR_K3S_VER} -> ${raw_target}). Upgrade to v1.$((cur_minor + 1)) first, verify health, then step again."
            fi
            local next_minor=$((cur_minor + 1))
            TARGET_K3S_VER="$(discover_k3s_channel "v1.${next_minor}")" \
                || die "Failed to resolve +1 minor hop channel 'v1.${next_minor}'."
            K3S_NOTES="capped +1 minor hop (channel '${K3S_CHANNEL}' is ${raw_target}; re-run after)"
        else
            TARGET_K3S_VER="$raw_target"
        fi

        local skewed_workers=()
        local i
        for i in "${!WORKER_NAMES[@]}"; do
            if [ "${WORKER_CUR_VERS[$i]}" != "$CUR_K3S_VER" ]; then
                skewed_workers+=("${WORKER_NAMES[$i]}=${WORKER_CUR_VERS[$i]}")
            fi
        done
        if [ "${#skewed_workers[@]}" -gt 0 ]; then
            local skew_msg="pre-existing skew: ${skewed_workers[*]}"
            K3S_NOTES="${K3S_NOTES:+${K3S_NOTES}; }${skew_msg}"
        fi

        recompute_k3s_flags_for_target "$TARGET_K3S_VER"

        if [ "$K3S_ACTION" = "upgrade" ]; then
            if [ -n "$PIN_K3S_VER" ] || [ "$K3S_MASTER_NEEDS_UPDATE" -eq 0 ]; then
                K3S_CANDIDATES=("$TARGET_K3S_VER")
            else
                local ceil_minor
                ceil_minor="$(semver_minor "$TARGET_K3S_VER")"
                local k3s_prefixes=("refs/tags/v1.${cur_minor}.*")
                [ "$ceil_minor" -gt "$cur_minor" ] && k3s_prefixes+=("refs/tags/v1.${ceil_minor}.*")
                local k3s_tags
                k3s_tags="$(enumerate_git_tags "https://github.com/k3s-io/k3s.git" "${k3s_prefixes[@]}")"
                mapfile -t K3S_CANDIDATES < <(filter_versions_in_range "k3s" "$CUR_K3S_VER" "$TARGET_K3S_VER" <<<"$k3s_tags")
                [ "${#K3S_CANDIDATES[@]}" -gt 0 ] || K3S_CANDIDATES=("$TARGET_K3S_VER")
            fi
        fi
    else
        TARGET_K3S_VER="-"
        K3S_ACTION="skipped"
    fi

    # --- Traefik (any stable major vX.Y.Z; annotates major jumps) ---
    if [ "$DO_TRAEFIK" -eq 1 ]; then
        if [ "$CUR_TRAEFIK_TAG" = "not-installed" ]; then
            TARGET_TRAEFIK_TAG="-"
            TRAEFIK_ACTION="skipped"
            TRAEFIK_NOTES="deployment/traefik not installed in cluster"
        else
            if [ -n "$PIN_TRAEFIK_VER" ]; then
                TARGET_TRAEFIK_TAG="$PIN_TRAEFIK_VER"
            else
                TARGET_TRAEFIK_TAG="$(discover_traefik_latest)" \
                    || die "Failed to discover latest Traefik release tag."
            fi
            if [ "$CUR_TRAEFIK_TAG" = "$TARGET_TRAEFIK_TAG" ]; then
                TRAEFIK_ACTION="up-to-date"
            elif [[ "$CUR_TRAEFIK_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ -z "$PIN_TRAEFIK_VER" ] && \
                 [ "$(k3s_ver_cmp "$CUR_TRAEFIK_TAG" "$TARGET_TRAEFIK_TAG")" -gt 0 ]; then
                TRAEFIK_ACTION="up-to-date"
                TRAEFIK_NOTES="live ${CUR_TRAEFIK_TAG} newer than discovered ${TARGET_TRAEFIK_TAG}"
            else
                TRAEFIK_ACTION="upgrade"
                if [[ "$CUR_TRAEFIK_TAG" =~ ^v[0-9]+(\.[0-9]+)?$ ]] || [ "$CUR_TRAEFIK_TAG" = "latest" ]; then
                    TRAEFIK_NOTES="pins floating ${CUR_TRAEFIK_TAG} -> exact ${TARGET_TRAEFIK_TAG}"
                elif is_major_jump "$CUR_TRAEFIK_TAG" "$TARGET_TRAEFIK_TAG"; then
                    TRAEFIK_NOTES="[MAJOR - review flags/RBAC/breaking changes]"
                fi
                if [ -n "$PIN_TRAEFIK_VER" ]; then
                    TRAEFIK_CANDIDATES=("$TARGET_TRAEFIK_TAG")
                else
                    local t_tags
                    t_tags="$(enumerate_git_tags "https://github.com/traefik/traefik.git" "refs/tags/v*")"
                    mapfile -t TRAEFIK_CANDIDATES < <(filter_versions_in_range "semver" "$CUR_TRAEFIK_TAG" "$TARGET_TRAEFIK_TAG" <<<"$t_tags")
                    [ "${#TRAEFIK_CANDIDATES[@]}" -gt 0 ] || TRAEFIK_CANDIDATES=("$TARGET_TRAEFIK_TAG")
                fi
            fi
        fi
    else
        CUR_TRAEFIK_TAG="-"
        TARGET_TRAEFIK_TAG="-"
        TRAEFIK_ACTION="skipped"
    fi

    # --- metrics-server ---
    if [ "$DO_MS" -eq 1 ]; then
        if [ "$CUR_MS_VER" = "not-installed" ]; then
            TARGET_MS_VER="-"
            MS_ACTION="skipped"
            MS_NOTES="deployment/metrics-server not installed in cluster"
        else
            if [ -n "$PIN_MS_VER" ]; then
                TARGET_MS_VER="$PIN_MS_VER"
            else
                TARGET_MS_VER="$(discover_metrics_server)" \
                    || die "Failed to discover latest metrics-server release."
            fi
            if [ "$CUR_MS_VER" = "$TARGET_MS_VER" ]; then
                MS_ACTION="up-to-date"
            elif [[ "$CUR_MS_VER" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ -z "$PIN_MS_VER" ] && \
                 [ "$(k3s_ver_cmp "$CUR_MS_VER" "$TARGET_MS_VER")" -gt 0 ]; then
                MS_ACTION="up-to-date"
                MS_NOTES="live ${CUR_MS_VER} newer than discovered ${TARGET_MS_VER}"
            else
                MS_ACTION="upgrade"
                if is_major_jump "$CUR_MS_VER" "$TARGET_MS_VER"; then
                    MS_NOTES="[MAJOR - review breaking changes]"
                fi
                if [ -n "$PIN_MS_VER" ]; then
                    MS_CANDIDATES=("$TARGET_MS_VER")
                else
                    local ms_tags
                    ms_tags="$(enumerate_git_tags "https://github.com/kubernetes-sigs/metrics-server.git" "refs/tags/v*")"
                    mapfile -t MS_CANDIDATES < <(filter_versions_in_range "semver" "$CUR_MS_VER" "$TARGET_MS_VER" <<<"$ms_tags")
                    [ "${#MS_CANDIDATES[@]}" -gt 0 ] || MS_CANDIDATES=("$TARGET_MS_VER")
                fi
            fi
        fi
    else
        CUR_MS_VER="-"
        TARGET_MS_VER="-"
        MS_ACTION="skipped"
    fi

    # --- kubectl (matched to effective cluster minor, strict +-1 skew gate) ---
    resolve_kubectl_for_effective_minor "$EFFECTIVE_CLUSTER_MINOR"
}

format_avail_count() {
    local action="$1" cnt="$2"
    if [ "$action" != "upgrade" ] || [ "$cnt" -eq 0 ]; then
        echo "-"
    elif [ "$cnt" -eq 1 ]; then
        echo "1 version"
    else
        echo "${cnt} versions"
    fi
}

print_upgrade_plan() {
    echo ""
    echo "========================================================================"
    echo " K3s Cluster Upgrade Plan"
    echo "========================================================================"
    {
        printf 'COMPONENT\tCURRENT\tLATEST\tAVAILABLE\tACTION\tNOTES\n'
        printf 'k3s\t%s\t%s\t%s\t%s\t%s\n' \
            "$CUR_K3S_VER" "$TARGET_K3S_VER" "$(format_avail_count "$K3S_ACTION" "${#K3S_CANDIDATES[@]}")" \
            "$K3S_ACTION" "${K3S_NOTES:-bundled CoreDNS/local-path auto-reconcile}"
        printf 'traefik\t%s\t%s\t%s\t%s\t%s\n' \
            "$CUR_TRAEFIK_TAG" "$TARGET_TRAEFIK_TAG" "$(format_avail_count "$TRAEFIK_ACTION" "${#TRAEFIK_CANDIDATES[@]}")" \
            "$TRAEFIK_ACTION" "${TRAEFIK_NOTES:--}"
        printf 'metrics-server\t%s\t%s\t%s\t%s\t%s\n' \
            "$CUR_MS_VER" "$TARGET_MS_VER" "$(format_avail_count "$MS_ACTION" "${#MS_CANDIDATES[@]}")" \
            "$MS_ACTION" "${MS_NOTES:--}"
        printf 'kubectl\t%s\t%s\t%s\t%s\t%s\n' \
            "$CUR_KUBECTL_VER" "$TARGET_KUBECTL_VER" "$(format_avail_count "$KUBECTL_ACTION" "${#KUBECTL_CANDIDATES[@]}")" \
            "$KUBECTL_ACTION" "${KUBECTL_NOTES:--}"
    } | awk -F'\t' '
    {
        rows[NR] = $0
        for (c = 1; c <= NF; c++) if (length($c) > w[c]) w[c] = length($c)
        if (NF > maxc) maxc = NF
    }
    END {
        for (r = 1; r <= NR; r++) {
            n = split(rows[r], f, "\t")
            for (c = 1; c <= maxc; c++) {
                val = (c <= n ? f[c] : "")
                if (c < maxc) printf "%-*s  ", w[c], val
                else printf "%s\n", val
            }
            if (r == 1) {
                for (c = 1; c <= maxc; c++) {
                    sep = ""
                    for (k = 1; k <= w[c]; k++) sep = sep "-"
                    if (c < maxc) printf "%s  ", sep
                    else printf "%s\n", sep
                }
            }
        }
    }'

    echo ""
    echo "Master (1st):     ${MASTER_NAME} (disable-agent: true, cold WAL-safe SQLite checkpoint)"
    if [ "${#COMPUTE_NAMES[@]}" -gt 0 ]; then
        echo "Compute workers:  ${COMPUTE_NAMES[*]} (1-by-1 drain -> swap -> uncordon)"
    fi
    if [ "${#INFRA_NAMES[@]}" -gt 0 ]; then
        local infra_drain_note="live restart without drain to preserve ingress; pass --drain-infra to drain"
        [ "$DRAIN_INFRA" -eq 1 ] && infra_drain_note="drain enabled via --drain-infra"
        echo "Infra worker(s):  ${INFRA_NAMES[*]} (${infra_drain_note})"
    fi
    echo "Stagger:          ${STAGGER_SECONDS}s between node restarts"
    echo "Checkpoint root:  ${BACKUP_ROOT} (and ${REMOTE_BACKUP_ROOT} on Pis, keeping last ${MAX_BACKUPS})"
    echo "========================================================================"
}

print_version_choices() {
    local label="$1" cur="$2" skew_note="$3"
    shift 3
    local cands=("$@")
    local n="${#cands[@]}"
    echo ""
    echo "Available ${label} versions (current: ${cur}, oldest -> newest):"
    local i
    for (( i = 0; i < n; i++ )); do
        local v="${cands[$i]}"
        local tags=""
        if [ "$i" -eq $((n - 1)) ]; then
            tags="[latest, default]"
        fi
        if [ -n "$skew_note" ] && [ "$v" = "$cur" ]; then
            tags="${tags:+${tags} }(${skew_note})"
        fi
        if is_major_jump "$cur" "$v"; then
            tags="${tags:+${tags} }[MAJOR - may have breaking flag/RBAC changes]"
        fi
        printf '  [%d] %s%s\n' "$((i + 1))" "$v" "${tags:+  ${tags}}"
    done
}

print_available_versions_summary() {
    if [ "$K3S_ACTION" = "upgrade" ] && [ "${#K3S_CANDIDATES[@]}" -gt 0 ]; then
        local sn=""
        [ "$K3S_MASTER_NEEDS_UPDATE" -eq 0 ] && [ "$K3S_ANY_WORKER_NEEDS_UPDATE" -eq 1 ] && sn="aligns skewed workers to master"
        print_version_choices "k3s" "$CUR_K3S_VER" "$sn" "${K3S_CANDIDATES[@]}"
    fi
    if [ "$TRAEFIK_ACTION" = "upgrade" ] && [ "${#TRAEFIK_CANDIDATES[@]}" -gt 0 ]; then
        print_version_choices "traefik" "$CUR_TRAEFIK_TAG" "" "${TRAEFIK_CANDIDATES[@]}"
    fi
    if [ "$MS_ACTION" = "upgrade" ] && [ "${#MS_CANDIDATES[@]}" -gt 0 ]; then
        print_version_choices "metrics-server" "$CUR_MS_VER" "" "${MS_CANDIDATES[@]}"
    fi
    if [ "$KUBECTL_ACTION" = "upgrade" ] && [ "${#KUBECTL_CANDIDATES[@]}" -gt 0 ]; then
        print_version_choices "kubectl" "$CUR_KUBECTL_VER" "" "${KUBECTL_CANDIDATES[@]}"
    fi
}

prompt_pick_version() {
    # Sets global PICKED_VERSION ("SKIP" or chosen tag)
    local label="$1" cur="$2" skew_note="$3"
    shift 3
    local cands=("$@")
    local n="${#cands[@]}"
    local default_ver="${cands[$((n - 1))]}"

    print_version_choices "$label" "$cur" "$skew_note" "${cands[@]}"
    echo "  [s] Skip ${label}"

    local choice
    while true; do
        read -r -p "Select ${label} version [1-${n}, s=skip, Enter=${default_ver}]: " choice || die "Upgrade aborted (EOF on input)."
        choice="$(printf '%s' "$choice" | tr -d '[:space:]')"
        if [ -z "$choice" ]; then
            PICKED_VERSION="$default_ver"
            return 0
        fi
        case "$choice" in
            s|S|skip|SKIP)
                PICKED_VERSION="SKIP"
                return 0
                ;;
        esac
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$n" ]; then
            PICKED_VERSION="${cands[$((choice - 1))]}"
            return 0
        fi
        echo "Invalid selection '${choice}'. Enter 1-${n}, 's' to skip, or press Enter for ${default_ver}."
    done
}

warn_if_major_jumps() {
    local any_major=0
    if [ "$TRAEFIK_ACTION" = "upgrade" ] && is_major_jump "$CUR_TRAEFIK_TAG" "$TARGET_TRAEFIK_TAG"; then
        warn "MAJOR Traefik upgrade selected (${CUR_TRAEFIK_TAG} -> ${TARGET_TRAEFIK_TAG}) — review CLI flags, RBAC, and breaking changes!"
        any_major=1
    fi
    if [ "$MS_ACTION" = "upgrade" ] && is_major_jump "$CUR_MS_VER" "$TARGET_MS_VER"; then
        warn "MAJOR metrics-server upgrade selected (${CUR_MS_VER} -> ${TARGET_MS_VER}) — review breaking changes!"
        any_major=1
    fi
    return 0
}

interactive_pick_versions() {
    # 1. K3s picker FIRST (because K3s choice determines kubectl's effective cluster minor!)
    if [ "$K3S_ACTION" = "upgrade" ] && [ -z "$PIN_K3S_VER" ]; then
        local prev_eff_minor="$EFFECTIVE_CLUSTER_MINOR"
        local sn=""
        [ "$K3S_MASTER_NEEDS_UPDATE" -eq 0 ] && [ "$K3S_ANY_WORKER_NEEDS_UPDATE" -eq 1 ] && sn="aligns skewed workers to master"
        prompt_pick_version "k3s" "$CUR_K3S_VER" "$sn" "${K3S_CANDIDATES[@]}"
        if [ "$PICKED_VERSION" = "SKIP" ]; then
            K3S_ACTION="skipped"
            TARGET_K3S_VER="-"
            recompute_k3s_flags_for_target "-"
        else
            TARGET_K3S_VER="$PICKED_VERSION"
            recompute_k3s_flags_for_target "$TARGET_K3S_VER"
        fi
        # Re-resolve kubectl ceiling & +-1 minor skew window if effective cluster minor changed
        if [ "$EFFECTIVE_CLUSTER_MINOR" != "$prev_eff_minor" ]; then
            if [ "$DO_KUBECTL" -eq 1 ]; then
                log "Effective cluster minor changed (1.${prev_eff_minor} -> 1.${EFFECTIVE_CLUSTER_MINOR}); re-resolving kubectl..."
            fi
            resolve_kubectl_for_effective_minor "$EFFECTIVE_CLUSTER_MINOR"
        fi
    fi

    # 2. Traefik picker
    if [ "$TRAEFIK_ACTION" = "upgrade" ] && [ -z "$PIN_TRAEFIK_VER" ]; then
        prompt_pick_version "traefik" "$CUR_TRAEFIK_TAG" "" "${TRAEFIK_CANDIDATES[@]}"
        if [ "$PICKED_VERSION" = "SKIP" ]; then
            TRAEFIK_ACTION="skipped"
            TARGET_TRAEFIK_TAG="-"
        else
            TARGET_TRAEFIK_TAG="$PICKED_VERSION"
        fi
    fi

    # 3. metrics-server picker
    if [ "$MS_ACTION" = "upgrade" ] && [ -z "$PIN_MS_VER" ]; then
        prompt_pick_version "metrics-server" "$CUR_MS_VER" "" "${MS_CANDIDATES[@]}"
        if [ "$PICKED_VERSION" = "SKIP" ]; then
            MS_ACTION="skipped"
            TARGET_MS_VER="-"
        else
            TARGET_MS_VER="$PICKED_VERSION"
        fi
    fi

    # 4. kubectl picker (using post-K3s effective cluster minor)
    if [ "$KUBECTL_ACTION" = "upgrade" ] && [ -z "$PIN_KUBECTL_VER" ]; then
        prompt_pick_version "kubectl" "$CUR_KUBECTL_VER" "" "${KUBECTL_CANDIDATES[@]}"
        if [ "$PICKED_VERSION" = "SKIP" ]; then
            KUBECTL_ACTION="skipped"
            TARGET_KUBECTL_VER="-"
        else
            TARGET_KUBECTL_VER="$PICKED_VERSION"
        fi
    fi
}

print_confirmed_selection() {
    echo ""
    echo "========================================================================"
    echo " Confirmed Upgrade Selection"
    echo "========================================================================"
    [ "$K3S_ACTION" = "upgrade" ] && printf '  - %-15s %s -> %s\n' "k3s:" "$CUR_K3S_VER" "$TARGET_K3S_VER"
    if [ "$TRAEFIK_ACTION" = "upgrade" ]; then
        local mnote=""
        is_major_jump "$CUR_TRAEFIK_TAG" "$TARGET_TRAEFIK_TAG" && mnote="  [MAJOR - review flags/RBAC/breaking changes]"
        printf '  - %-15s %s -> %s%s\n' "traefik:" "$CUR_TRAEFIK_TAG" "$TARGET_TRAEFIK_TAG" "$mnote"
    fi
    if [ "$MS_ACTION" = "upgrade" ]; then
        local mnote=""
        is_major_jump "$CUR_MS_VER" "$TARGET_MS_VER" && mnote="  [MAJOR - review breaking changes]"
        printf '  - %-15s %s -> %s%s\n' "metrics-server:" "$CUR_MS_VER" "$TARGET_MS_VER" "$mnote"
    fi
    [ "$KUBECTL_ACTION" = "upgrade" ] && printf '  - %-15s %s -> %s\n' "kubectl:" "$CUR_KUBECTL_VER" "$TARGET_KUBECTL_VER"
    echo "========================================================================"
    warn_if_major_jumps
}

# ---------------------------------------------------------------------------
# Binary Staging & Push Helpers (Zero /tmp tmpfs writes on Pis!)
# ---------------------------------------------------------------------------
extract_sha256_for_asset() {
    local asset="$1" sha_file="$2"
    awk -v f="$asset" '{sub(/^\*/, "", $2); if ($2 == f) {print $1; exit}}' "$sha_file"
}

stage_k3s_binary_locally() {
    local ver="$1"
    local enc_ver="${ver//+/%2B}"
    local base_url="https://github.com/k3s-io/k3s/releases/download/${enc_ver}"
    STAGE_DIR="$(mktemp -d /tmp/k3s-upgrade-stage-XXXXXXXX)"

    log "Downloading ${K3S_BIN_NAME} (${ver}) and ${K3S_SHA_NAME} once on workstation..."
    curl -fsSL --connect-timeout 15 --max-time 600 \
        "${base_url}/${K3S_SHA_NAME}" -o "${STAGE_DIR}/${K3S_SHA_NAME}"
    curl -fsSL --connect-timeout 15 --max-time 600 \
        "${base_url}/${K3S_BIN_NAME}" -o "${STAGE_DIR}/${K3S_BIN_NAME}"

    local expected_sha actual_sha
    expected_sha="$(extract_sha256_for_asset "$K3S_BIN_NAME" "${STAGE_DIR}/${K3S_SHA_NAME}")"
    [ -n "$expected_sha" ] || die "Could not locate SHA-256 entry for '${K3S_BIN_NAME}' in ${K3S_SHA_NAME}."
    actual_sha="$(sha256sum "${STAGE_DIR}/${K3S_BIN_NAME}" | awk '{print $1}')"
    if [ "$expected_sha" != "$actual_sha" ]; then
        die "SHA-256 mismatch for ${K3S_BIN_NAME}: expected ${expected_sha}, got ${actual_sha}."
    fi

    chmod 0755 "${STAGE_DIR}/${K3S_BIN_NAME}"
    STAGED_K3S_BIN="${STAGE_DIR}/${K3S_BIN_NAME}"
    STAGED_K3S_SHA="$actual_sha"
    log "Verified ${K3S_BIN_NAME} SHA-256: ${STAGED_K3S_SHA}"
}

push_k3s_binary_to_disk() {
    local user="$1" host="$2" bin_path="$3" expected_sha="$4"
    # Stream directly onto ext4 at /usr/local/bin/.k3s.new (NEVER /tmp tmpfs!)
    if ! ssh_run_stdin "$user" "$host" \
        "sudo sh -c 'umask 077; rm -f /usr/local/bin/.k3s.new; cat > /usr/local/bin/.k3s.new && chmod 0755 /usr/local/bin/.k3s.new'" \
        < "$bin_path"; then
        ssh_run "$user" "$host" "sudo rm -f /usr/local/bin/.k3s.new" 2>/dev/null || true
        die "Failed streaming ${bin_path} to ${host} (cleaned up partial /usr/local/bin/.k3s.new)."
    fi

    local remote_sha
    remote_sha="$(ssh_run "$user" "$host" "sha256sum /usr/local/bin/.k3s.new | awk '{print \$1}'")"
    if [ "$remote_sha" != "$expected_sha" ]; then
        ssh_run "$user" "$host" "sudo rm -f /usr/local/bin/.k3s.new" 2>/dev/null || true
        die "Remote SHA-256 mismatch on ${host}: expected ${expected_sha}, got ${remote_sha}."
    fi
}

wait_for_master_readyz() {
    local timeout_sec="${1:-240}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout_sec" ]; do
        local res
        res="$(master_ssh "sudo k3s kubectl get --raw=/readyz 2>/dev/null || true" | tr -d '[:space:]')"
        if [ "$res" = "ok" ]; then
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    return 1
}

wait_for_coredns_ready() {
    local timeout_sec="${1:-120}"
    if ! master_ssh "sudo k3s kubectl get deployment coredns -n kube-system >/dev/null 2>&1"; then
        return 0
    fi
    local elapsed=0
    while [ "$elapsed" -lt "$timeout_sec" ]; do
        local ready
        ready="$(master_ssh "sudo k3s kubectl get deployment coredns -n kube-system -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true" | tr -d '[:space:]')"
        if [[ "$ready" =~ ^[1-9][0-9]*$ ]]; then
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    return 1
}

wait_for_worker_ready() {
    local k8s_node="$1" expected_ver="$2" timeout_sec="${3:-180}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout_sec" ]; do
        local info
        info="$(master_ssh "sudo k3s kubectl get node '${k8s_node}' -o json 2>/dev/null || true")"
        if [ -n "$info" ] && check_worker_ready_json "$expected_ver" <<<"$info"; then
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    return 1
}

# ---------------------------------------------------------------------------
# Phase 0 — Checkpoint Initialization
# ---------------------------------------------------------------------------
init_checkpoint() {
    RUN_TS="$(date +%Y%m%d-%H%M%S)"
    CKPT_DIR="${BACKUP_ROOT}/${RUN_TS}"
    (
        umask 077
        mkdir -p "${CKPT_DIR}/repo/metrics-server"
        chmod 0700 "${CKPT_DIR}"
    )

    CKPT_RUN_TS="$RUN_TS"
    CKPT_OLD_K3S_VER="$CUR_K3S_VER"
    CKPT_TARGET_K3S_VER="$TARGET_K3S_VER"
    CKPT_OLD_TRAEFIK_TAG="$CUR_TRAEFIK_TAG"
    CKPT_TARGET_TRAEFIK_TAG="$TARGET_TRAEFIK_TAG"
    CKPT_OLD_MS_VER="$CUR_MS_VER"
    CKPT_TARGET_MS_VER="$TARGET_MS_VER"
    CKPT_OLD_KUBECTL_VER="$CUR_KUBECTL_VER"
    CKPT_TARGET_KUBECTL_VER="$TARGET_KUBECTL_VER"
    CKPT_KUBECTL_PATH="$KUBECTL_BIN_PATH"

    # Snapshot clean repo manifests (used for clean offline rollback instead of raw kubectl exports)
    cp -p "$TRAEFIK_MANIFEST" "${CKPT_DIR}/repo/traefik.yaml"
    cp -p "${MS_KUSTOMIZE_DIR}/kustomization.yaml" "${CKPT_DIR}/repo/metrics-server/kustomization.yaml"
    cp -p "${MS_KUSTOMIZE_DIR}/metrics-server-patch.yaml" "${CKPT_DIR}/repo/metrics-server/metrics-server-patch.yaml"

    # Snapshot offline old-components.yaml for metrics-server rollback
    if [ "$MS_ACTION" = "upgrade" ] && [ "$CUR_MS_VER" != "not-installed" ]; then
        log "Caching pre-upgrade metrics-server ${CUR_MS_VER} components.yaml for offline rollback..."
        curl -fsSL --connect-timeout 15 --max-time 60 \
            "https://github.com/kubernetes-sigs/metrics-server/releases/download/${CUR_MS_VER}/components.yaml" \
            -o "${CKPT_DIR}/old-components.yaml"
    fi

    # Snapshot current workstation kubectl binary
    if [ "$KUBECTL_ACTION" = "upgrade" ] && [ -n "$KUBECTL_BIN_PATH" ]; then
        cp -p "$KUBECTL_BIN_PATH" "${CKPT_DIR}/kubectl.prev"
    fi

    save_checkpoint_env
    ln -sfn "${CKPT_DIR}" "${BACKUP_ROOT}/latest"

    # Prune old local & remote backups BEFORE staging new binaries (keeps MAX_BACKUPS total)
    prune_local_backups "$CKPT_DIR"
    if [ "$K3S_ACTION" = "upgrade" ]; then
        log "Pruning old remote K3s backups (keeping last ${MAX_BACKUPS} total)..."
        prune_remote_backups "$MASTER_USER" "$MASTER_HOST" "$RUN_TS"
        local i
        for i in "${!WORKER_NAMES[@]}"; do
            prune_remote_backups "${WORKER_USERS[$i]}" "${WORKER_HOSTS[$i]}" "$RUN_TS"
        done
    fi
}

# ---------------------------------------------------------------------------
# Rollback Primitives (Used Both by Auto-Rollback & Standalone --rollback)
# ---------------------------------------------------------------------------
rollback_master_from_checkpoint() {
    local ts="$CKPT_RUN_TS"
    local remote_dir="${REMOTE_BACKUP_ROOT}/${ts}"
    log "Rolling back K3s master (${MASTER_NAME}) to ${CKPT_OLD_K3S_VER} (including SQLite state.db)..."

    master_ssh "sudo sh -c 'umask 077; mkdir -p \"${remote_dir}\" && chmod 0700 \"${remote_dir}\"'"

    # Ensure master-state.tar.gz is available on master (push fallback from workstation if pruned)
    if ! master_ssh "sudo test -f '${remote_dir}/master-state.tar.gz'"; then
        [ -f "${CKPT_DIR}/master-state.tar.gz" ] || die "master-state.tar.gz missing on both master and ${CKPT_DIR}!"
        log "Pushing fallback master-state.tar.gz from ${CKPT_DIR} to ${MASTER_NAME}..."
        master_ssh_stdin "sudo sh -c 'umask 077; cat > \"${remote_dir}/master-state.tar.gz\"'" < "${CKPT_DIR}/master-state.tar.gz"
    fi
    if [ -n "$CKPT_MASTER_STATE_SHA256" ]; then
        local rsha
        rsha="$(master_ssh "sudo sha256sum '${remote_dir}/master-state.tar.gz' | awk '{print \$1}'")"
        [ "$rsha" = "$CKPT_MASTER_STATE_SHA256" ] || die "master-state.tar.gz SHA-256 mismatch on ${MASTER_NAME}!"
    fi

    # Ensure k3s.prev is available on master (push fallback from workstation if pruned)
    if ! master_ssh "sudo test -f '${remote_dir}/k3s.prev'"; then
        [ -f "${CKPT_DIR}/k3s.prev" ] || die "k3s.prev missing on both master and ${CKPT_DIR}!"
        log "Pushing fallback k3s.prev from ${CKPT_DIR} to ${MASTER_NAME}..."
        master_ssh_stdin "sudo sh -c 'umask 077; cat > \"${remote_dir}/k3s.prev\" && chmod 0755 \"${remote_dir}/k3s.prev\"'" < "${CKPT_DIR}/k3s.prev"
    fi
    if [ -n "$CKPT_K3S_PREV_SHA256" ]; then
        local bsha
        bsha="$(master_ssh "sudo sha256sum '${remote_dir}/k3s.prev' | awk '{print \$1}'")"
        [ "$bsha" = "$CKPT_K3S_PREV_SHA256" ] || die "k3s.prev SHA-256 mismatch on ${MASTER_NAME}!"
    fi

    # Stop k3s -> wipe post-upgrade db/* (WAL/SHM!) -> restore archive + binary -> start k3s
    master_ssh_stdin "sudo bash -s" <<EOF
set -euo pipefail
systemctl stop k3s
if systemctl is-active --quiet k3s; then
    echo "Error: k3s.service failed to stop before DB restore" >&2
    exit 1
fi
rm -rf /var/lib/rancher/k3s/server/db/*
tar -xzf "${remote_dir}/master-state.tar.gz" -C /
cp -p "${remote_dir}/k3s.prev" /usr/local/bin/.k3s.rollback
chmod 0755 /usr/local/bin/.k3s.rollback
mv -f /usr/local/bin/.k3s.rollback /usr/local/bin/k3s
rm -f /usr/local/bin/.k3s.new
systemctl daemon-reload
systemctl start --no-block k3s
EOF

    if ! wait_for_master_readyz 300; then
        die "Master ${MASTER_NAME} failed to become ready after rollback! Inspect 'sudo journalctl -u k3s' on ${MASTER_NAME}."
    fi
    CKPT_MASTER_UPGRADED="0"
    save_checkpoint_env
    log "Master ${MASTER_NAME} rolled back cleanly to $(master_ssh "k3s --version | awk 'NR==1 {print \$3}'")."
}

rollback_single_worker() {
    local w_name="$1" w_host="$2" w_user="$3"
    local ts="$CKPT_RUN_TS"
    local remote_dir="${REMOTE_BACKUP_ROOT}/${ts}"
    log "Rolling back worker ${w_name} to pre-upgrade binary..."

    ssh_run "$w_user" "$w_host" "sudo sh -c 'umask 077; mkdir -p \"${remote_dir}\" && chmod 0700 \"${remote_dir}\"'"

    local expected_sha=""
    if ssh_run "$w_user" "$w_host" "sudo test -f '${remote_dir}/k3s.prev'"; then
        # Prefer per-worker recorded checksum (handles pre-existing worker skew cleanly!)
        if ssh_run "$w_user" "$w_host" "sudo test -f '${remote_dir}/k3s.prev.sha256'"; then
            expected_sha="$(ssh_run "$w_user" "$w_host" "sudo cat '${remote_dir}/k3s.prev.sha256'" | tr -d '[:space:]')"
        else
            expected_sha="$CKPT_K3S_PREV_SHA256"
        fi
    else
        [ -f "${CKPT_DIR}/k3s.prev" ] || die "k3s.prev missing on both ${w_name} and ${CKPT_DIR}!"
        log "Pushing fallback k3s.prev from ${CKPT_DIR} to ${w_name}..."
        ssh_run_stdin "$w_user" "$w_host" \
            "sudo sh -c 'umask 077; cat > \"${remote_dir}/k3s.prev\" && chmod 0755 \"${remote_dir}/k3s.prev\"'" \
            < "${CKPT_DIR}/k3s.prev"
        expected_sha="$CKPT_K3S_PREV_SHA256"
    fi

    if [ -n "$expected_sha" ]; then
        local bsha
        bsha="$(ssh_run "$w_user" "$w_host" "sudo sha256sum '${remote_dir}/k3s.prev' | awk '{print \$1}'")"
        [ "$bsha" = "$expected_sha" ] || die "k3s.prev SHA-256 mismatch on ${w_name} (expected ${expected_sha}, got ${bsha})!"
    fi

    ssh_run_stdin "$w_user" "$w_host" "sudo bash -s" <<EOF
set -euo pipefail
systemctl stop k3s-agent
cp -p "${remote_dir}/k3s.prev" /usr/local/bin/.k3s.rollback
chmod 0755 /usr/local/bin/.k3s.rollback
mv -f /usr/local/bin/.k3s.rollback /usr/local/bin/k3s
rm -f /usr/local/bin/.k3s.new
systemctl start --no-block k3s-agent
EOF

    # Verify k3s-agent service is active after rollback
    local elapsed=0 active=0
    while [ "$elapsed" -lt 60 ]; do
        if ssh_run "$w_user" "$w_host" "sudo systemctl is-active --quiet k3s-agent"; then
            active=1
            break
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    if [ "$active" -ne 1 ]; then
        warn "k3s-agent did not report active on ${w_name} within 60s after rollback."
    else
        log "Worker ${w_name} k3s-agent active at $(ssh_run "$w_user" "$w_host" "k3s --version | awk 'NR==1 {print \$3}'")."
    fi
}

rollback_traefik() {
    local apply_live="${1:-1}"
    log "Rolling back Traefik to ${CKPT_OLD_TRAEFIK_TAG}..."
    if [ "$apply_live" -eq 1 ]; then
        local rb_manifest="${CKPT_DIR}/repo/traefik.yaml"
        [ -f "$rb_manifest" ] || die "Checkpointed Traefik manifest missing: ${rb_manifest}"

        local tmp_rb="${STAGE_DIR}/traefik-rollback-${CKPT_RUN_TS}.yaml"
        update_traefik_manifest_file "$rb_manifest" "$tmp_rb" "$CKPT_OLD_TRAEFIK_TAG"
        master_ssh_stdin "sudo k3s kubectl apply -f -" < "$tmp_rb"
        rm -f "$tmp_rb"
        master_ssh "sudo k3s kubectl rollout status deployment/traefik -n traefik --timeout=420s"
    fi
    CKPT_TRAEFIK_UPGRADED="0"
    CKPT_REPO_TRAEFIK_SYNCED="0"
    save_checkpoint_env
}

rollback_metrics_server() {
    local apply_live="${1:-1}"
    log "Rolling back metrics-server to ${CKPT_OLD_MS_VER}..."
    if [ "$apply_live" -eq 1 ]; then
        [ -f "${CKPT_DIR}/old-components.yaml" ] || die "Offline rollback manifest missing: ${CKPT_DIR}/old-components.yaml"
        local remote_ms="${REMOTE_BACKUP_ROOT}/${CKPT_RUN_TS}/ms-rollback"
        master_ssh "sudo sh -c 'umask 077; rm -rf \"${remote_ms}\" && mkdir -p \"${remote_ms}\"'"
        master_ssh_stdin "sudo tee '${remote_ms}/components.yaml' >/dev/null" < "${CKPT_DIR}/old-components.yaml"
        master_ssh_stdin "sudo tee '${remote_ms}/kustomization.yaml' >/dev/null" < "${CKPT_DIR}/repo/metrics-server/kustomization.yaml"
        master_ssh_stdin "sudo tee '${remote_ms}/metrics-server-patch.yaml' >/dev/null" < "${CKPT_DIR}/repo/metrics-server/metrics-server-patch.yaml"
        master_ssh "sudo k3s kubectl apply -k '${remote_ms}'"
        master_ssh "sudo rm -rf '${remote_ms}'"
        master_ssh "sudo k3s kubectl rollout status deployment/metrics-server -n kube-system --timeout=420s"
    fi
    CKPT_MS_UPGRADED="0"
    CKPT_REPO_MS_SYNCED="0"
    save_checkpoint_env
}

rollback_kubectl() {
    log "Rolling back workstation kubectl to ${CKPT_OLD_KUBECTL_VER}..."
    local prev="${CKPT_DIR}/kubectl.prev"
    local dest="${CKPT_KUBECTL_PATH:-/usr/local/bin/kubectl}"
    [ -f "$prev" ] || die "Checkpointed kubectl binary missing: ${prev}"
    sudo install -o root -g root -m 0755 "$prev" "$dest"
    CKPT_KUBECTL_UPGRADED="0"
    save_checkpoint_env
    log "Restored ${dest}."
}

# ---------------------------------------------------------------------------
# Phase 1 — Master Upgrade (pi-10.lan, Cold WAL-Safe Backup + Atomic Swap)
# ---------------------------------------------------------------------------
upgrade_master() {
    local remote_dir="${REMOTE_BACKUP_ROOT}/${RUN_TS}"
    log "=== Phase 1: Upgrading K3s master ${MASTER_NAME} (${CUR_K3S_VER} -> ${TARGET_K3S_VER}) ==="

    master_ssh "sudo sh -c 'umask 077; mkdir -p \"${remote_dir}\" && chmod 0700 \"${remote_dir}\"'"
    log "Streaming verified ${K3S_BIN_NAME} directly to ext4 disk on ${MASTER_NAME}..."
    push_k3s_binary_to_disk "$MASTER_USER" "$MASTER_HOST" "$STAGED_K3S_BIN" "$STAGED_K3S_SHA"

    log "Stopping k3s on ${MASTER_NAME} for cold WAL-safe SQLite backup + atomic binary swap..."
    master_ssh_stdin "sudo bash -s" <<EOF
set -euo pipefail
umask 077
recover_on_err() {
    rm -f /usr/local/bin/.k3s.new
    systemctl start k3s || true
}
trap recover_on_err ERR
systemctl stop k3s
if systemctl is-active --quiet k3s; then
    echo "Error: k3s.service did not stop cleanly" >&2
    exit 1
fi
cp -p /usr/local/bin/k3s "${remote_dir}/k3s.prev"
chmod 0755 "${remote_dir}/k3s.prev"
tar -czf "${remote_dir}/master-state.tar.gz" -C / \
    var/lib/rancher/k3s/server/db \
    var/lib/rancher/k3s/server/token \
    var/lib/rancher/k3s/server/tls \
    var/lib/rancher/k3s/server/cred \
    etc/rancher/k3s/config.yaml
chmod 0600 "${remote_dir}/master-state.tar.gz"
EOF

    # Stream root-owned 0600 archive & uncompressed k3s.prev to workstation checkpoint dir with SHA-256 verify
    log "Streaming master SQLite backup & k3s.prev to ${CKPT_DIR} (0600, SHA-256 verified)..."
    local r_state_sha l_state_sha r_prev_sha l_prev_sha
    r_state_sha="$(master_ssh "sudo sha256sum '${remote_dir}/master-state.tar.gz' | awk '{print \$1}'")"
    (
        umask 077
        master_ssh "sudo cat '${remote_dir}/master-state.tar.gz'" > "${CKPT_DIR}/master-state.tar.gz"
        chmod 0600 "${CKPT_DIR}/master-state.tar.gz"
    )
    l_state_sha="$(sha256sum "${CKPT_DIR}/master-state.tar.gz" | awk '{print $1}')"
    if [ "$r_state_sha" != "$l_state_sha" ]; then
        master_ssh "sudo rm -f /usr/local/bin/.k3s.new && sudo systemctl start k3s" || true
        die "Master backup transfer SHA-256 mismatch (${r_state_sha} != ${l_state_sha}). Restarted original k3s."
    fi

    r_prev_sha="$(master_ssh "sudo sha256sum '${remote_dir}/k3s.prev' | awk '{print \$1}'")"
    (
        umask 077
        master_ssh "sudo cat '${remote_dir}/k3s.prev'" > "${CKPT_DIR}/k3s.prev"
        chmod 0700 "${CKPT_DIR}/k3s.prev"
    )
    l_prev_sha="$(sha256sum "${CKPT_DIR}/k3s.prev" | awk '{print $1}')"
    if [ "$r_prev_sha" != "$l_prev_sha" ]; then
        master_ssh "sudo rm -f /usr/local/bin/.k3s.new && sudo systemctl start k3s" || true
        die "k3s.prev transfer SHA-256 mismatch (${r_prev_sha} != ${l_prev_sha}). Restarted original k3s."
    fi

    # Record CKPT_MASTER_UPGRADED=1 BEFORE live binary swap so --no-auto-rollback & crash recovery always roll back master!
    CKPT_MASTER_STATE_SHA256="$l_state_sha"
    CKPT_K3S_PREV_SHA256="$l_prev_sha"
    CKPT_MASTER_UPGRADED="1"
    save_checkpoint_env

    # Atomic rename(2) swap & non-blocking start (avoids systemd 90s cold-unpack timeout on Pi 3B uSD;
    # wait_for_master_readyz below is the authoritative readiness gate and triggers AUTO_ROLLBACK on real failure)
    log "Swapping /usr/local/bin/k3s atomically and starting k3s.service on ${MASTER_NAME}..."
    if ! master_ssh "sudo mv -f /usr/local/bin/.k3s.new /usr/local/bin/k3s && sudo systemctl start --no-block k3s"; then
        warn "Failed to swap/start k3s.service on ${MASTER_NAME}!"
        if [ "$AUTO_ROLLBACK" -eq 1 ]; then
            rollback_master_from_checkpoint
            die "Phase 1 swap/start failed and was automatically rolled back cleanly (no workers were modified)."
        fi
        die "Phase 1 swap/start failed (--no-auto-rollback set). Run '$0 --rollback ${CKPT_DIR}' to revert."
    fi

    log "Waiting for ${MASTER_NAME} API server /readyz (up to 300s)..."
    if ! wait_for_master_readyz 300; then
        warn "Master ${MASTER_NAME} failed to reach /readyz == ok after upgrade!"
        if [ "$AUTO_ROLLBACK" -eq 1 ]; then
            rollback_master_from_checkpoint
            die "Phase 1 failed and was automatically rolled back cleanly (no workers were modified)."
        fi
        die "Phase 1 failed (--no-auto-rollback set). Run '$0 --rollback ${CKPT_DIR}' to revert."
    fi

    local new_mver
    new_mver="$(master_ssh "k3s --version | awk 'NR==1 {print \$3}'")"
    if [ "$new_mver" != "$TARGET_K3S_VER" ]; then
        warn "Expected master version ${TARGET_K3S_VER}, got '${new_mver}'."
        if [ "$AUTO_ROLLBACK" -eq 1 ]; then
            rollback_master_from_checkpoint
            die "Master version verification failed and was automatically rolled back."
        fi
        die "Master version verification failed (--no-auto-rollback set). Run '$0 --rollback ${CKPT_DIR}' to revert."
    fi

    log "Master ${MASTER_NAME} upgraded cleanly to ${new_mver}."

    # Wait for bundled K3s system deployments (CoreDNS, local-path-provisioner) to settle
    local dep
    for dep in coredns local-path-provisioner; do
        if master_ssh "sudo k3s kubectl get deployment '${dep}' -n kube-system >/dev/null 2>&1"; then
            log "Verifying bundled kube-system/${dep} rollout (timeout 300s)..."
            if ! master_ssh "sudo k3s kubectl rollout status 'deployment/${dep}' -n kube-system --timeout=300s"; then
                warn "Bundled kube-system/${dep} failed to roll out cleanly after master upgrade!"
                if [ "$AUTO_ROLLBACK" -eq 1 ]; then
                    rollback_master_from_checkpoint
                    die "Bundled ${dep} rollout failed; master automatically rolled back (no workers were modified)."
                fi
                die "Bundled ${dep} rollout failed (--no-auto-rollback set). Run '$0 --rollback ${CKPT_DIR}' to revert."
            fi
        fi
    done
}

# ---------------------------------------------------------------------------
# Phase 2 — Workers Upgrade (1-by-1, Compute First then Infra, Stagger >=60s)
# ---------------------------------------------------------------------------
upgrade_workers() {
    local remote_dir="${REMOTE_BACKUP_ROOT}/${RUN_TS}"
    log "=== Phase 2: Upgrading K3s workers 1-by-1 (stagger: ${STAGGER_SECONDS}s) ==="

    if [ "$K3S_MASTER_NEEDS_UPDATE" -eq 1 ]; then
        log "Staggering ${STAGGER_SECONDS}s after master restart before touching workers..."
        refresh_sudo_ticket
        sleep "$STAGGER_SECONDS"
    fi

    # Capture workstation fallback k3s.prev from the first worker actually needing upgrade (skew-safe!)
    if [ -z "$CKPT_K3S_PREV_SHA256" ] && [ "${#WORKER_NAMES[@]}" -gt 0 ]; then
        local idx
        for idx in "${!WORKER_NAMES[@]}"; do
            if [ "${WORKER_CUR_VERS[$idx]}" != "$TARGET_K3S_VER" ]; then
                (
                    umask 077
                    ssh_run "${WORKER_USERS[$idx]}" "${WORKER_HOSTS[$idx]}" "sudo cat /usr/local/bin/k3s" > "${CKPT_DIR}/k3s.prev"
                    chmod 0700 "${CKPT_DIR}/k3s.prev"
                )
                CKPT_K3S_PREV_SHA256="$(sha256sum "${CKPT_DIR}/k3s.prev" | awk '{print $1}')"
                save_checkpoint_env
                break
            fi
        done
    fi

    local upgraded_count=0
    local i
    for i in "${!WORKER_NAMES[@]}"; do
        local w_name="${WORKER_NAMES[$i]}"
        local w_host="${WORKER_HOSTS[$i]}"
        local w_user="${WORKER_USERS[$i]}"
        local k8s_node="${WORKER_K8S_NAMES[$i]}"
        local is_infra="${WORKER_IS_INFRA[$i]}"

        if [ "${WORKER_CUR_VERS[$i]}" = "$TARGET_K3S_VER" ]; then
            log "Worker ${w_name} (${k8s_node}) is already at ${TARGET_K3S_VER} — skipping."
            continue
        fi

        if [ "$upgraded_count" -gt 0 ]; then
            log "Staggering ${STAGGER_SECONDS}s before next worker (${w_name})..."
            refresh_sudo_ticket
            sleep "$STAGGER_SECONDS"
        fi

        local should_drain=1
        if [ "$is_infra" -eq 1 ] && [ "$DRAIN_INFRA" -eq 0 ]; then
            should_drain=0
        fi

        # Wait for CoreDNS before draining next compute worker
        if [ "$should_drain" -eq 1 ]; then
            if ! wait_for_coredns_ready 120; then
                die "CoreDNS in kube-system is not Ready; halting before draining ${k8s_node}."
            fi
        fi

        log "Upgrading worker ${w_name} (K8s node: ${k8s_node}, drain=${should_drain})..."
        ssh_run "$w_user" "$w_host" "sudo sh -c 'umask 077; mkdir -p \"${remote_dir}\" && chmod 0700 \"${remote_dir}\" && cp -p /usr/local/bin/k3s \"${remote_dir}/k3s.prev\" && chmod 0755 \"${remote_dir}/k3s.prev\" && sha256sum \"${remote_dir}/k3s.prev\" | awk \"{print \\\$1}\" > \"${remote_dir}/k3s.prev.sha256\"'"
        push_k3s_binary_to_disk "$w_user" "$w_host" "$STAGED_K3S_BIN" "$STAGED_K3S_SHA"

        local drained=0
        if [ "$should_drain" -eq 1 ]; then
            log "Draining ${k8s_node} (timeout 180s)..."
            log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl drain '${k8s_node}' --ignore-daemonsets --delete-emptydir-data --timeout=180s"
            if ! master_ssh "sudo k3s kubectl drain '${k8s_node}' --ignore-daemonsets --delete-emptydir-data --timeout=180s"; then
                warn "Drain failed on ${k8s_node} (possible AppArmor/Terminating hang or PDB). Uncordoning immediately..."
                master_ssh "sudo k3s kubectl uncordon '${k8s_node}'" || true
                ssh_run "$w_user" "$w_host" "sudo rm -f /usr/local/bin/.k3s.new" || true
                die "Halted before modifying ${w_name}. Remaining workers untouched. To revert full cluster: $0 --rollback ${CKPT_DIR}"
            fi
            drained=1
        else
            log "Skipping drain on dedicated infra node ${k8s_node} (containerd-shim keeps Traefik/metrics-server serving across restart)."
        fi

        # Persist worker in CKPT_UPGRADED_WORKERS BEFORE live binary swap (safe for --no-auto-rollback & crash recovery!)
        append_upgraded_worker "$w_name"
        save_checkpoint_env

        if ! ssh_run "$w_user" "$w_host" "sudo systemctl stop k3s-agent && sudo mv -f /usr/local/bin/.k3s.new /usr/local/bin/k3s && sudo systemctl start --no-block k3s-agent"; then
            warn "k3s-agent restart failed on ${w_name}!"
            if [ "$AUTO_ROLLBACK" -eq 1 ]; then
                rollback_single_worker "$w_name" "$w_host" "$w_user"
                [ "$drained" -eq 1 ] && master_ssh "sudo k3s kubectl uncordon '${k8s_node}'" || true
                remove_upgraded_worker "$w_name"
                save_checkpoint_env
                die "Rolled back ${w_name} and halted. To revert full cluster: $0 --rollback ${CKPT_DIR}"
            fi
            [ "$drained" -eq 1 ] && master_ssh "sudo k3s kubectl uncordon '${k8s_node}'" || true
            die "Failed on ${w_name} (--no-auto-rollback set). To revert full cluster: $0 --rollback ${CKPT_DIR}"
        fi

        log "Waiting for ${k8s_node} to report Ready at ${TARGET_K3S_VER} (up to 240s)..."
        if ! wait_for_worker_ready "$k8s_node" "$TARGET_K3S_VER" 240; then
            warn "Worker ${k8s_node} did not reach Ready at ${TARGET_K3S_VER} within 240s!"
            if [ "$AUTO_ROLLBACK" -eq 1 ]; then
                rollback_single_worker "$w_name" "$w_host" "$w_user"
                [ "$drained" -eq 1 ] && master_ssh "sudo k3s kubectl uncordon '${k8s_node}'" || true
                remove_upgraded_worker "$w_name"
                save_checkpoint_env
                die "Rolled back ${w_name} and halted. To revert full cluster: $0 --rollback ${CKPT_DIR}"
            fi
            [ "$drained" -eq 1 ] && master_ssh "sudo k3s kubectl uncordon '${k8s_node}'" || true
            die "Failed on ${w_name} (--no-auto-rollback set). To revert full cluster: $0 --rollback ${CKPT_DIR}"
        fi

        if [ "$drained" -eq 1 ]; then
            log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl uncordon '${k8s_node}'"
            master_ssh "sudo k3s kubectl uncordon '${k8s_node}'"
        fi

        upgraded_count=$((upgraded_count + 1))
        log "Worker ${w_name} (${k8s_node}) upgraded cleanly to ${TARGET_K3S_VER}."
    done
}

# ---------------------------------------------------------------------------
# Phase 3 — Ecosystem Updates (Traefik & metrics-server)
# ---------------------------------------------------------------------------
prepull_image_on_infra() {
    local img="$1"
    if [ "${#INFRA_NAMES[@]}" -eq 0 ]; then
        return 0
    fi
    local i
    for i in "${!INFRA_NAMES[@]}"; do
        log "Pre-pulling ${img} on infra node ${INFRA_NAMES[$i]} to minimize Recreate blip..."
        log_cmd "ssh ${INFRA_NAMES[$i]}: sudo k3s crictl pull '${img}'"
        if ! ssh_run "${INFRA_USERS[$i]}" "${INFRA_HOSTS[$i]}" "sudo k3s crictl pull '${img}'"; then
            warn "Pre-pull of ${img} on ${INFRA_NAMES[$i]} failed; kubelet will attempt pull on apply."
        fi
    done
}

upgrade_traefik() {
    log "=== Phase 3a: Upgrading Traefik (${CUR_TRAEFIK_TAG} -> ${TARGET_TRAEFIK_TAG}) ==="
    refresh_sudo_ticket
    local new_img="docker.io/library/traefik:${TARGET_TRAEFIK_TAG}"
    prepull_image_on_infra "$new_img"

    [ -n "$STAGE_DIR" ] || STAGE_DIR="$(mktemp -d /tmp/k3s-upgrade-stage-XXXXXXXX)"
    local rendered="${STAGE_DIR}/traefik.yaml"
    update_traefik_manifest_file "$TRAEFIK_MANIFEST" "$rendered" "$TARGET_TRAEFIK_TAG"

    log "Validating Traefik manifest via server-side dry-run..."
    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl apply --dry-run=server -f -"
    master_ssh_stdin "sudo k3s kubectl apply --dry-run=server -f -" < "$rendered"

    # Persist CKPT_TRAEFIK_UPGRADED=1 BEFORE live apply
    CKPT_TRAEFIK_UPGRADED="1"
    save_checkpoint_env

    log "Applying Traefik ${TARGET_TRAEFIK_TAG} and waiting for rollout (timeout 420s)..."
    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl apply -f -"
    master_ssh_stdin "sudo k3s kubectl apply -f -" < "$rendered"
    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl rollout status deployment/traefik -n traefik --timeout=420s"
    if ! master_ssh "sudo k3s kubectl rollout status deployment/traefik -n traefik --timeout=420s"; then
        warn "Traefik rollout failed!"
        if [ "$AUTO_ROLLBACK" -eq 1 ]; then
            rollback_traefik 1
            die "Traefik failed and was rolled back cleanly to ${CUR_TRAEFIK_TAG} (state.db untouched)."
        fi
        die "Traefik rollout failed (--no-auto-rollback set). Run '$0 --rollback ${CKPT_DIR}' to revert."
    fi

    log "Traefik upgraded cleanly to ${TARGET_TRAEFIK_TAG}."
}

upgrade_metrics_server() {
    log "=== Phase 3b: Upgrading metrics-server (${CUR_MS_VER} -> ${TARGET_MS_VER}) ==="
    refresh_sudo_ticket
    [ -n "$STAGE_DIR" ] || STAGE_DIR="$(mktemp -d /tmp/k3s-upgrade-stage-XXXXXXXX)"
    local ms_local="${STAGE_DIR}/metrics-server"
    mkdir -p "$ms_local"
    cp -p "${MS_KUSTOMIZE_DIR}/kustomization.yaml" "${ms_local}/kustomization.yaml"
    cp -p "${MS_KUSTOMIZE_DIR}/metrics-server-patch.yaml" "${ms_local}/metrics-server-patch.yaml"

    local ms_url="https://github.com/kubernetes-sigs/metrics-server/releases/download/${TARGET_MS_VER}/components.yaml"
    log "Downloading metrics-server ${TARGET_MS_VER} components.yaml..."
    curl -fsSL --connect-timeout 15 --max-time 60 "$ms_url" -o "${ms_local}/components.yaml"

    local remote_ms="${REMOTE_BACKUP_ROOT}/${RUN_TS}/ms-stage"
    master_ssh "sudo sh -c 'umask 077; rm -rf \"${remote_ms}\" && mkdir -p \"${remote_ms}\"'"
    master_ssh_stdin "sudo tee '${remote_ms}/components.yaml' >/dev/null" < "${ms_local}/components.yaml"
    master_ssh_stdin "sudo tee '${remote_ms}/kustomization.yaml' >/dev/null" < "${ms_local}/kustomization.yaml"
    master_ssh_stdin "sudo tee '${remote_ms}/metrics-server-patch.yaml' >/dev/null" < "${ms_local}/metrics-server-patch.yaml"

    # Extract rendered image from kustomize without early exit (avoids SIGPIPE under pipefail!)
    local ms_img
    ms_img="$(master_ssh "sudo k3s kubectl kustomize '${remote_ms}'" | awk '/^[[:space:]]*image:[[:space:]]*.*metrics-server/ {if (!found) {print $2; found=1}}')"
    if [ -n "$ms_img" ]; then
        prepull_image_on_infra "$ms_img"
    fi

    log "Validating Kustomized metrics-server via server-side dry-run..."
    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl apply --dry-run=server -k '${remote_ms}'"
    if ! master_ssh "sudo k3s kubectl apply --dry-run=server -k '${remote_ms}'"; then
        master_ssh "sudo rm -rf '${remote_ms}'" || true
        die "metrics-server ${TARGET_MS_VER} failed server-side dry-run against k3s/infra/metrics-server-patch.yaml. No changes applied."
    fi

    # Persist CKPT_MS_UPGRADED=1 BEFORE live apply
    CKPT_MS_UPGRADED="1"
    save_checkpoint_env

    log "Applying Kustomized metrics-server ${TARGET_MS_VER} (timeout 420s)..."
    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl apply -k '${remote_ms}'"
    master_ssh "sudo k3s kubectl apply -k '${remote_ms}'"
    master_ssh "sudo rm -rf '${remote_ms}'" || true

    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl rollout status deployment/metrics-server -n kube-system --timeout=420s"
    if ! master_ssh "sudo k3s kubectl rollout status deployment/metrics-server -n kube-system --timeout=420s"; then
        warn "metrics-server rollout failed!"
        if [ "$AUTO_ROLLBACK" -eq 1 ]; then
            rollback_metrics_server 1
            die "metrics-server failed and was rolled back cleanly to ${CUR_MS_VER} (state.db untouched)."
        fi
        die "metrics-server rollout failed (--no-auto-rollback set). Run '$0 --rollback ${CKPT_DIR}' to revert."
    fi

    log "metrics-server upgraded cleanly to ${TARGET_MS_VER}."
}

# ---------------------------------------------------------------------------
# Phase 4 — Workstation kubectl Update (SHA-256 Verified)
# ---------------------------------------------------------------------------
upgrade_kubectl() {
    log "=== Phase 4: Upgrading workstation kubectl (${CUR_KUBECTL_VER} -> ${TARGET_KUBECTL_VER}) ==="
    [ -n "$STAGE_DIR" ] || STAGE_DIR="$(mktemp -d /tmp/k3s-upgrade-stage-XXXXXXXX)"
    local base_url="https://dl.k8s.io/release/${TARGET_KUBECTL_VER}/bin/linux/${LOCAL_ARCH}"

    curl -fsSL --connect-timeout 15 --max-time 120 "${base_url}/kubectl" -o "${STAGE_DIR}/kubectl"
    curl -fsSL --connect-timeout 15 --max-time 30 "${base_url}/kubectl.sha256" -o "${STAGE_DIR}/kubectl.sha256"

    local exp_sha act_sha
    exp_sha="$(tr -d '[:space:]' < "${STAGE_DIR}/kubectl.sha256")"
    act_sha="$(sha256sum "${STAGE_DIR}/kubectl" | awk '{print $1}')"
    if [ "$exp_sha" != "$act_sha" ]; then
        die "kubectl SHA-256 mismatch: expected ${exp_sha}, got ${act_sha}."
    fi

    # Persist CKPT_KUBECTL_UPGRADED=1 BEFORE live install
    CKPT_KUBECTL_UPGRADED="1"
    save_checkpoint_env

    run_cmd sudo install -o root -g root -m 0755 "${STAGE_DIR}/kubectl" "$KUBECTL_BIN_PATH"
    local installed_ver
    installed_ver="$(parse_kubectl_client_version_json <<<"$("$KUBECTL_BIN_PATH" version --client -o json)")"
    if [ "$installed_ver" != "$TARGET_KUBECTL_VER" ]; then
        warn "kubectl verification mismatch (expected ${TARGET_KUBECTL_VER}, got ${installed_ver})."
        if [ "$AUTO_ROLLBACK" -eq 1 ]; then
            rollback_kubectl
            die "kubectl verification failed and was rolled back to ${CUR_KUBECTL_VER}."
        fi
        die "kubectl verification failed (--no-auto-rollback set)."
    fi

    log "Workstation kubectl upgraded cleanly to ${installed_ver} at ${KUBECTL_BIN_PATH}."
}

# ---------------------------------------------------------------------------
# Phase 5 — End-to-End Post-Upgrade Verification
# ---------------------------------------------------------------------------
post_upgrade_verify() {
    log "=== Phase 5: End-to-End Cluster Verification ==="
    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl get nodes -o wide"
    master_ssh "sudo k3s kubectl get nodes -o wide"

    if master_ssh "sudo k3s kubectl get deployment metrics-server -n kube-system >/dev/null 2>&1"; then
        log "Verifying end-to-end metrics-server + egress-selector-mode: pod ('kubectl top nodes', up to 90s)..."
        log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl top nodes"
        local elapsed=0 top_ok=0
        while [ "$elapsed" -lt 90 ]; do
            if master_ssh "sudo k3s kubectl top nodes" 2>/dev/null; then
                top_ok=1
                break
            fi
            sleep 10
            elapsed=$((elapsed + 10))
        done
        if [ "$top_ok" -ne 1 ]; then
            warn "'kubectl top nodes' did not return metrics within 90s (metrics-server may still be completing its first scrape)."
        fi
    fi

    if [ -x "${SCRIPT_DIR}/status.sh" ]; then
        echo ""
        "${SCRIPT_DIR}/status.sh" || warn "status.sh reported an issue; review output above."
    fi

    echo ""
    echo "========================================================================"
    echo " Cluster upgrade complete!"
    echo " Checkpoint saved: ${CKPT_DIR}"
    echo " To roll back:     $0 --rollback ${CKPT_DIR}"
    echo "========================================================================"
}

# ---------------------------------------------------------------------------
# Standalone --rollback Mode (Strictly Reversed Skew-Safe Order)
# ---------------------------------------------------------------------------
run_rollback_mode() {
    local target_dir=""
    if [ "$ROLLBACK_TARGET" = "latest" ]; then
        [ -L "${BACKUP_ROOT}/latest" ] || [ -d "${BACKUP_ROOT}/latest" ] \
            || die "No 'latest' checkpoint found under ${BACKUP_ROOT}."
        target_dir="$(cd "${BACKUP_ROOT}/latest" && pwd)"
    elif [ -d "$ROLLBACK_TARGET" ]; then
        target_dir="$(cd "$ROLLBACK_TARGET" && pwd)"
    elif [ -d "${BACKUP_ROOT}/${ROLLBACK_TARGET}" ]; then
        target_dir="$(cd "${BACKUP_ROOT}/${ROLLBACK_TARGET}" && pwd)"
    else
        die "Checkpoint directory not found: ${ROLLBACK_TARGET}"
    fi

    CKPT_DIR="$target_dir"
    load_checkpoint_env "${CKPT_DIR}/checkpoint.env"

    echo ""
    echo "========================================================================"
    echo " K3s Cluster Rollback Plan"
    echo "========================================================================"
    echo " Checkpoint:      ${CKPT_DIR} (run ${CKPT_RUN_TS})"
    [ "$CKPT_KUBECTL_UPGRADED" = "1" ] && echo " - kubectl:       ${CKPT_TARGET_KUBECTL_VER} -> ${CKPT_OLD_KUBECTL_VER}"
    if [ "$CKPT_MS_UPGRADED" = "1" ]; then
        if [ "$CKPT_MASTER_UPGRADED" = "1" ]; then
            echo " - metrics-server:${CKPT_TARGET_MS_VER} -> ${CKPT_OLD_MS_VER} (restored via state.db)"
        else
            echo " - metrics-server:${CKPT_TARGET_MS_VER} -> ${CKPT_OLD_MS_VER} (offline kustomize)"
        fi
    fi
    if [ "$CKPT_TRAEFIK_UPGRADED" = "1" ]; then
        if [ "$CKPT_MASTER_UPGRADED" = "1" ]; then
            echo " - traefik:       ${CKPT_TARGET_TRAEFIK_TAG} -> ${CKPT_OLD_TRAEFIK_TAG} (restored via state.db)"
        else
            echo " - traefik:       ${CKPT_TARGET_TRAEFIK_TAG} -> ${CKPT_OLD_TRAEFIK_TAG}"
        fi
    fi
    [ -n "$CKPT_UPGRADED_WORKERS" ]    && echo " - K3s workers:   ${CKPT_UPGRADED_WORKERS} -> ${CKPT_OLD_K3S_VER} (stagger ${STAGGER_SECONDS}s, BEFORE master)"
    [ "$CKPT_MASTER_UPGRADED" = "1" ]  && echo " - K3s master:    ${MASTER_NAME} -> ${CKPT_OLD_K3S_VER} + SQLite state.db restore"
    echo ""
    if [ "$CKPT_MASTER_UPGRADED" = "1" ]; then
        echo " WARNING: Restoring SQLite state.db reverts Kubernetes API object changes"
        echo "          made after checkpoint ${CKPT_RUN_TS} (on-disk worker PV data is preserved)."
    fi
    echo "========================================================================"

    if [ "$DRY_RUN" -eq 1 ]; then
        log "Dry-run complete (--check): no rollback actions were taken."
        exit 0
    fi

    if [ "$CKPT_KUBECTL_UPGRADED" != "1" ] && [ "$CKPT_MS_UPGRADED" != "1" ] && \
       [ "$CKPT_TRAEFIK_UPGRADED" != "1" ] && [ -z "$CKPT_UPGRADED_WORKERS" ] && \
       [ "$CKPT_MASTER_UPGRADED" != "1" ]; then
        log "Nothing in checkpoint ${CKPT_DIR} requires rollback."
        exit 0
    fi

    # Pre-flight SSH reachability for master + all upgraded workers BEFORE mutating anything
    local check_targets=()
    if [ "$CKPT_MASTER_UPGRADED" = "1" ] || [ "$CKPT_TRAEFIK_UPGRADED" = "1" ] || [ "$CKPT_MS_UPGRADED" = "1" ]; then
        check_targets+=("$MASTER_NAME" "$MASTER_HOST" "$MASTER_USER")
    fi
    local rb_workers=()
    if [ -n "$CKPT_UPGRADED_WORKERS" ]; then
        IFS=',' read -r -a rb_workers <<< "$CKPT_UPGRADED_WORKERS"
        local w j
        for w in ${rb_workers[@]+"${rb_workers[@]}"}; do
            [ -n "$w" ] || continue
            for j in "${!WORKER_NAMES[@]}"; do
                if [ "${WORKER_NAMES[$j]}" = "$w" ]; then
                    check_targets+=("${WORKER_NAMES[$j]}" "${WORKER_HOSTS[$j]}" "${WORKER_USERS[$j]}")
                    break
                fi
            done
        done
    fi
    if [ "${#check_targets[@]}" -gt 0 ]; then
        log "Verifying SSH reachability of all rollback targets before mutating state..."
        verify_ssh_reachability_list "${check_targets[@]}"
    fi

    if [ "$AUTO_YES" -ne 1 ]; then
        local confirm
        read -r -p "Proceed with rollback? [y/N]: " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo "Rollback aborted by user."
            exit 0
        fi
    fi

    if [ "$CKPT_KUBECTL_UPGRADED" = "1" ]; then
        log "Caching workstation sudo credentials for kubectl rollback..."
        sudo -v
    fi

    acquire_lock
    STAGE_DIR="$(mktemp -d /tmp/k3s-rollback-stage-XXXXXXXX)"

    # 1. Revert workstation kubectl
    if [ "$CKPT_KUBECTL_UPGRADED" = "1" ]; then
        rollback_kubectl
    fi

    # 2. Revert infra Deployments (if master DB is also being restored, skip redundant kubectl apply
    #    that would fail if master is down or be wiped by state.db restore anyway; still revert repo files!)
    local apply_infra_live=1
    [ "$CKPT_MASTER_UPGRADED" = "1" ] && apply_infra_live=0

    if [ "$CKPT_MS_UPGRADED" = "1" ]; then
        rollback_metrics_server "$apply_infra_live"
    fi
    if [ "$CKPT_TRAEFIK_UPGRADED" = "1" ]; then
        rollback_traefik "$apply_infra_live"
    fi

    # 3. Revert upgraded workers FIRST (prevents kubelet > kube-apiserver skew!)
    if [ "${#rb_workers[@]}" -gt 0 ]; then
        local idx=0 w j
        for w in "${rb_workers[@]}"; do
            [ -n "$w" ] || continue
            local found=0
            for j in "${!WORKER_NAMES[@]}"; do
                if [ "${WORKER_NAMES[$j]}" = "$w" ]; then
                    if [ "$idx" -gt 0 ]; then
                        log "Staggering ${STAGGER_SECONDS}s before next worker rollback (${w})..."
                        refresh_sudo_ticket
                        sleep "$STAGGER_SECONDS"
                    fi
                    rollback_single_worker "${WORKER_NAMES[$j]}" "${WORKER_HOSTS[$j]}" "${WORKER_USERS[$j]}"
                    remove_upgraded_worker "$w"
                    save_checkpoint_env
                    idx=$((idx + 1))
                    found=1
                    break
                fi
            done
            if [ "$found" -eq 0 ]; then
                warn "Worker '${w}' from checkpoint not found in current hosts.ini — skipping."
            fi
        done
        if [ "$CKPT_MASTER_UPGRADED" = "1" ] && [ "$idx" -gt 0 ]; then
            log "Staggering ${STAGGER_SECONDS}s before rolling back master..."
            sleep "$STAGGER_SECONDS"
        fi
    fi

    # 4. Revert master + SQLite state.db LAST
    if [ "$CKPT_MASTER_UPGRADED" = "1" ]; then
        rollback_master_from_checkpoint
    fi

    log "Rollback complete. Verifying nodes:"
    log_cmd "ssh ${MASTER_NAME}: sudo k3s kubectl get nodes -o wide"
    master_ssh "sudo k3s kubectl get nodes -o wide"
    if [ -x "${SCRIPT_DIR}/status.sh" ]; then
        echo ""
        "${SCRIPT_DIR}/status.sh" || true
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"

    # shellcheck source=_inventory.sh
    source "${SCRIPT_DIR}/_inventory.sh"
    print_script_banner "$0" "$@"
    load_k3s_groups
    check_local_tools
    warn_if_no_ssh_agent

    if [ "$ROLLBACK_MODE" -eq 1 ]; then
        run_rollback_mode
        exit 0
    fi

    preflight_nodes_and_cluster
    resolve_targets
    print_upgrade_plan

    if [ "$DRY_RUN" -eq 1 ]; then
        print_available_versions_summary
        echo ""
        log "Dry-run complete (--check): no changes were made."
        exit 0
    fi

    if [ "$K3S_ACTION" != "upgrade" ] && [ "$TRAEFIK_ACTION" != "upgrade" ] && \
       [ "$MS_ACTION" != "upgrade" ] && [ "$KUBECTL_ACTION" != "upgrade" ]; then
        log "Everything selected is already up-to-date. Nothing to do."
        exit 0
    fi

    if [ "$AUTO_YES" -ne 1 ]; then
        interactive_pick_versions

        if [ "$K3S_ACTION" != "upgrade" ] && [ "$TRAEFIK_ACTION" != "upgrade" ] && \
           [ "$MS_ACTION" != "upgrade" ] && [ "$KUBECTL_ACTION" != "upgrade" ]; then
            log "All components skipped or up-to-date. Nothing to do."
            exit 0
        fi

        print_confirmed_selection

        local confirm
        read -r -p "Proceed with upgrade? [y/N]: " confirm || confirm=""
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo "Upgrade aborted by user."
            exit 0
        fi
    else
        warn_if_major_jumps
    fi

    # Cache workstation sudo credentials upfront ONLY when kubectl will be updated
    if [ "$KUBECTL_ACTION" = "upgrade" ]; then
        log "Caching workstation sudo credentials upfront for Phase 4 kubectl install..."
        sudo -v
    fi

    acquire_lock
    init_checkpoint

    if [ "$K3S_ACTION" = "upgrade" ]; then
        stage_k3s_binary_locally "$TARGET_K3S_VER"
        if [ "$K3S_MASTER_NEEDS_UPDATE" -eq 1 ]; then
            upgrade_master
        else
            log "Master ${MASTER_NAME} is already at ${TARGET_K3S_VER} — proceeding to workers."
        fi
        if [ "$K3S_ANY_WORKER_NEEDS_UPDATE" -eq 1 ]; then
            upgrade_workers
        fi
    fi

    if [ "$TRAEFIK_ACTION" = "upgrade" ]; then
        upgrade_traefik
    fi

    if [ "$MS_ACTION" = "upgrade" ]; then
        upgrade_metrics_server
    fi

    if [ "$KUBECTL_ACTION" = "upgrade" ]; then
        upgrade_kubectl
    fi

    post_upgrade_verify
}

main "$@"
