#!/usr/bin/env bash
# Standalone idempotent host baseline script for 2 vCPU / 4 GiB Debian 12 K3s nodes.
# Configures journald limits + memory drop-in, zstd zram swap (with fail-closed K3s
# swap guard), and VM sysctls. Mirrors roles/vhosts/k3s_2c4g_node_baseline.
set -euo pipefail

CHECK_MODE=false
RUN_JOURNALD=true
RUN_ZRAM=true
ENABLE_JOURNALD_MEM_LIMITS=true
CHANGED=false

JOURNALD_DROPIN="/etc/systemd/journald.conf.d/90-k3s-2c4g-limits.conf"
JOURNALD_SVC_DROPIN="/etc/systemd/system/systemd-journald.service.d/90-memory-limits.conf"
JOURNALD_SYSTEM_MAX_USE="200M"
JOURNALD_RUNTIME_MAX_USE="64M"
JOURNALD_MAX_RETENTION="7day"
JOURNALD_MEM_HIGH="24M"
JOURNALD_MEM_MAX="48M"
JOURNALD_VACUUM_SIZE="200M"
JOURNALD_VACUUM_TIME="7day"

ZRAM_CONF="/etc/systemd/zram-generator.conf"
ZRAM_MODULES_LOAD="/etc/modules-load.d/zram.conf"
ZRAM_DEVICE="zram0"
ZRAM_SWAP_DEV="/dev/zram0"
ZRAM_SIZE_EXPR="min(ram / 2, 1536)"
ZRAM_ALGO="zstd" # Fallback on kernels without zstd: lz4
ZRAM_PRIORITY="100"

SYSCTL_CONF="/etc/sysctl.d/90-zram-swap.conf"
K3S_CONFIG="/etc/rancher/k3s/config.yaml"
K3S_SERVICE="k3s.service"
K3S_BIN="/usr/local/bin/k3s"

usage() {
  cat <<'EOF'
Usage: apply-k3s-2c4g-baseline.sh [OPTIONS]

Apply 2c4g K3s host baseline on Debian 12 (journald limits, 1.5 GiB zstd zram swap,
and zram VM sysctls) with a fail-closed K3s/kubelet swap safety check.

Options:
  --check, --dry-run    Read-only preflight and planned diff summary (no mutations)
  --journald-only       Apply only journald limits, memory drop-in, and vacuum
  --zram-only           Apply only K3s swap guard, zram swap, and zram VM sysctls
  --no-memory-limits    Skip systemd-journald.service.d/90-memory-limits.conf
  --algo <name>         Override zram compression algorithm (default: zstd; e.g. lz4)
  -h, --help            Show this help message and exit

Exit codes:
  0  Success (or clean dry-run)
  1  Preflight or runtime failure
  2  Invalid CLI usage
EOF
}

log() {
  printf '[k3s-2c4g-baseline] %s\n' "$*"
}

err() {
  printf '[k3s-2c4g-baseline] ERROR: %s\n' "$*" >&2
}

die() {
  err "$*"
  exit 1
}

parse_args() {
  local journald_only=false
  local zram_only=false

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check|--dry-run)
        CHECK_MODE=true
        shift
        ;;
      --journald-only)
        journald_only=true
        shift
        ;;
      --zram-only)
        zram_only=true
        shift
        ;;
      --no-memory-limits)
        ENABLE_JOURNALD_MEM_LIMITS=false
        shift
        ;;
      --algo)
        if [[ $# -lt 2 || -z "$2" ]]; then
          err "--algo requires a value (e.g. zstd or lz4)"
          exit 2
        fi
        ZRAM_ALGO="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        err "Unknown option: $1"
        usage >&2
        exit 2
        ;;
    esac
  done

  if [[ "$journald_only" == true && "$zram_only" == true ]]; then
    err "--journald-only and --zram-only are mutually exclusive"
    exit 2
  fi
  if [[ "$journald_only" == true ]]; then
    RUN_ZRAM=false
  elif [[ "$zram_only" == true ]]; then
    RUN_JOURNALD=false
  fi

  case "$ZRAM_ALGO" in
    zstd|lz4|lz4hc|lzo-rle|lzo) ;;
    *)
      err "Unsupported zram compression algorithm: $ZRAM_ALGO"
      exit 2
      ;;
  esac
}

require_debian() {
  if [[ ! -r /etc/os-release ]]; then
    die "/etc/os-release not found; Debian 12 is required"
  fi
  # shellcheck source=/dev/null
  source /etc/os-release
  if [[ "${ID:-}" != "debian" && "${ID_LIKE:-}" != *debian* ]]; then
    die "Unsupported OS (${ID:-unknown}); this script targets Debian/Ubuntu hosts"
  fi
}

require_privileges() {
  if [[ "$(id -u)" -ne 0 ]]; then
    if [[ "$CHECK_MODE" == true ]]; then
      log "WARNING: running --check without root; kubelet configz or journald reads may fail"
    else
      die "Must run as root (use sudo) when not in --check mode"
    fi
  fi
}

print_snapshot() {
  local label="$1"
  log "=== Snapshot: ${label} ==="
  if command -v df >/dev/null 2>&1; then
    df -h / || true
  fi
  if command -v journalctl >/dev/null 2>&1; then
    journalctl --disk-usage || true
  fi
  if command -v swapon >/dev/null 2>&1; then
    log "swapon --show:"
    swapon --show || true
  fi
  if command -v zramctl >/dev/null 2>&1; then
    log "zramctl:"
    zramctl || true
  fi
  if command -v sysctl >/dev/null 2>&1; then
    sysctl vm.swappiness vm.page-cluster vm.vfs_cache_pressure || true
  fi
}

# Writes content atomically to dest if content differs.
# Returns 0 when file changed (or would change in --check mode), 1 when unchanged.
write_file_if_changed() {
  local dest="$1"
  local content="$2"
  local dir tmp

  dir="$(dirname "$dest")"
  if [[ -f "$dest" ]]; then
    if printf '%s' "$content" | cmp -s - "$dest"; then
      log "Unchanged: $dest"
      return 1
    fi
  fi

  if [[ "$CHECK_MODE" == true ]]; then
    log "[DRY-RUN] Would update: $dest"
    return 0
  fi

  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.tmp.k3s-2c4g.XXXXXX")"
  printf '%s' "$content" > "$tmp"
  chmod 0644 "$tmp"
  chown root:root "$tmp"
  mv -f "$tmp" "$dest"
  log "Updated: $dest"
  CHANGED=true
  return 0
}

k3s_swap_guard() {
  log "Running fail-closed K3s/cgroup v2 swap safety guard..."

  local fstype
  fstype="$(stat -fc %T /sys/fs/cgroup 2>/dev/null || true)"
  if [[ "$fstype" != "cgroup2fs" ]]; then
    die "/sys/fs/cgroup filesystem is '${fstype:-unknown}', expected 'cgroup2fs'"
  fi
  log "OK: cgroup2fs verified at /sys/fs/cgroup"

  if [[ -f "$K3S_CONFIG" ]]; then
    if grep -Eiq '(fail-swap-on[[:space:]]*[=:][[:space:]]*true|failSwapOn[[:space:]]*:[[:space:]]*true)' "$K3S_CONFIG"; then
      die "$K3S_CONFIG forces failSwapOn=true; refusing to enable zram swap"
    fi
    log "OK: $K3S_CONFIG does not force failSwapOn=true"
  fi

  local exec_start
  exec_start="$(systemctl show -p ExecStart --value "$K3S_SERVICE" 2>/dev/null || true)"
  if [[ -n "$exec_start" ]]; then
    if printf '%s' "$exec_start" | grep -Eiq 'fail-swap-on[[:space:]]*[=:][[:space:]]*true'; then
      die "$K3S_SERVICE ExecStart forces fail-swap-on=true; refusing to enable zram swap"
    fi
  fi

  if systemctl is-active --quiet "$K3S_SERVICE"; then
    local node_name=""
    if [[ -f "$K3S_CONFIG" ]]; then
      node_name="$(sed -nE 's/^[[:space:]]*node-name[[:space:]]*:[[:space:]]*['\''"]?([^'\''" #]+).*/\1/p' "$K3S_CONFIG" | head -n1)"
    fi
    if [[ -z "$node_name" ]]; then
      node_name="$(hostname)"
    fi

    if [[ ! -x "$K3S_BIN" ]]; then
      die "$K3S_SERVICE is active but $K3S_BIN is not executable; cannot verify live kubelet configz"
    fi
    if ! command -v python3 >/dev/null 2>&1; then
      die "python3 is required to parse live kubelet configz"
    fi

    local raw_path configz_json
    raw_path="/api/v1/nodes/${node_name}/proxy/configz"
    if ! configz_json="$("$K3S_BIN" kubectl get --raw "$raw_path")"; then
      die "Failed querying live kubelet configz (${raw_path}); refusing to enable zram swap"
    fi

    printf '%s' "$configz_json" | python3 -c '
import json, sys
data = json.load(sys.stdin)
cfg = data.get("kubeletconfig")
if not isinstance(cfg, dict):
    print("FAIL: missing kubeletconfig in configz response", file=sys.stderr)
    sys.exit(1)
val = cfg.get("failSwapOn")
if val is not False:
    print("FAIL: live kubeletconfig.failSwapOn is %r, expected False" % (val,), file=sys.stderr)
    sys.exit(1)
memory_swap = json.dumps(cfg.get("memorySwap", {}))
print("OK: live kubeletconfig verified: failSwapOn=false, memorySwap=%s" % memory_swap)
' || die "Live kubelet failSwapOn verification failed; refusing to enable zram swap"
  else
    log "OK: $K3S_SERVICE is not active; skipped live kubelet configz query"
  fi
}

apply_journald() {
  log "Applying journald retention and memory limits..."
  local journald_content svc_content restart_needed=false reload_needed=false

  journald_content="$(cat <<EOF
# Managed by scripts/apply-k3s-2c4g-baseline.sh
[Journal]
Compress=yes
SystemMaxUse=${JOURNALD_SYSTEM_MAX_USE}
SystemKeepFree=1G
SystemMaxFileSize=32M
MaxFileSec=1day
MaxRetentionSec=${JOURNALD_MAX_RETENTION}
RuntimeMaxUse=${JOURNALD_RUNTIME_MAX_USE}
RuntimeMaxFileSize=16M
RateLimitIntervalSec=30s
RateLimitBurst=1000
SyncIntervalSec=5m
EOF
)"
  journald_content="${journald_content}"$'\n'

  if write_file_if_changed "$JOURNALD_DROPIN" "$journald_content"; then
    restart_needed=true
  fi

  if [[ "$ENABLE_JOURNALD_MEM_LIMITS" == true ]]; then
    svc_content="$(cat <<EOF
# Managed by scripts/apply-k3s-2c4g-baseline.sh
[Service]
MemoryAccounting=yes
MemoryHigh=${JOURNALD_MEM_HIGH}
MemoryMax=${JOURNALD_MEM_MAX}
EOF
)"
    svc_content="${svc_content}"$'\n'
    if write_file_if_changed "$JOURNALD_SVC_DROPIN" "$svc_content"; then
      reload_needed=true
      restart_needed=true
    fi
  fi

  if [[ "$CHECK_MODE" == true ]]; then
    log "[DRY-RUN] Would run: journalctl --rotate && journalctl --vacuum-size=${JOURNALD_VACUUM_SIZE} --vacuum-time=${JOURNALD_VACUUM_TIME}"
    return 0
  fi

  if [[ "$reload_needed" == true ]]; then
    systemctl daemon-reload
  fi
  if [[ "$restart_needed" == true ]]; then
    systemctl restart systemd-journald
  fi

  journalctl --rotate
  journalctl --vacuum-size="$JOURNALD_VACUUM_SIZE" --vacuum-time="$JOURNALD_VACUUM_TIME"
}

check_zram_kernel_support() {
  if ! modinfo zram >/dev/null 2>&1; then
    die "zram kernel module is unavailable on this host"
  fi
  if [[ "$ZRAM_ALGO" == "zstd" ]]; then
    if ! modinfo zstd_compress >/dev/null 2>&1 && ! grep -q -E '^name[[:space:]]*:[[:space:]]*zstd$' /proc/crypto 2>/dev/null; then
      die "zstd compression is unavailable; re-run with --algo lz4"
    fi
  fi
}

apply_zram_and_sysctl() {
  k3s_swap_guard
  check_zram_kernel_support

  log "Configuring ${ZRAM_DEVICE} (${ZRAM_SIZE_EXPR}, ${ZRAM_ALGO}, prio=${ZRAM_PRIORITY})..."

  if ! dpkg -s systemd-zram-generator >/dev/null 2>&1; then
    if [[ "$CHECK_MODE" == true ]]; then
      log "[DRY-RUN] Would install package: systemd-zram-generator"
    else
      DEBIAN_FRONTEND=noninteractive apt-get update
      DEBIAN_FRONTEND=noninteractive apt-get install -y systemd-zram-generator
      CHANGED=true
    fi
  else
    log "OK: systemd-zram-generator already installed"
  fi

  local modules_content zram_content sysctl_content zram_changed=false sysctl_changed=false
  modules_content="# Managed by scripts/apply-k3s-2c4g-baseline.sh"$'\n'"zram"$'\n'
  zram_content="$(cat <<EOF
# Managed by scripts/apply-k3s-2c4g-baseline.sh
# Fallback compression-algorithm on kernels without zstd: lz4
[${ZRAM_DEVICE}]
zram-size = ${ZRAM_SIZE_EXPR}
compression-algorithm = ${ZRAM_ALGO}
swap-priority = ${ZRAM_PRIORITY}
EOF
)"
  zram_content="${zram_content}"$'\n'

  sysctl_content="$(cat <<'EOF'
# Managed by scripts/apply-k3s-2c4g-baseline.sh
vm.swappiness = 100
vm.page-cluster = 0
vm.vfs_cache_pressure = 100
EOF
)"
  sysctl_content="${sysctl_content}"$'\n'

  write_file_if_changed "$ZRAM_MODULES_LOAD" "$modules_content" || true
  if write_file_if_changed "$ZRAM_CONF" "$zram_content"; then
    zram_changed=true
  fi
  if write_file_if_changed "$SYSCTL_CONF" "$sysctl_content"; then
    sysctl_changed=true
  fi

  if [[ "$CHECK_MODE" == true ]]; then
    log "[DRY-RUN] Would load zram module, reload systemd, activate ${ZRAM_SWAP_DEV}, and run sysctl --system"
    return 0
  fi

  if [[ ! -d /sys/module/zram ]]; then
    modprobe zram
    CHANGED=true
  fi

  local swap_active=false
  if swapon --noheadings --raw --output=NAME | grep -Fxq "$ZRAM_SWAP_DEV"; then
    swap_active=true
  fi

  if [[ "$zram_changed" == true || "$swap_active" == false ]]; then
    systemctl daemon-reload
    systemctl start "systemd-zram-setup@${ZRAM_DEVICE}.service"
    systemctl start "dev-${ZRAM_DEVICE}.swap"
    CHANGED=true
  fi

  if ! swapon --noheadings --raw --output=NAME | grep -Fxq "$ZRAM_SWAP_DEV"; then
    die "Expected ${ZRAM_SWAP_DEV} to be active in swapon --show after setup"
  fi

  if [[ "$sysctl_changed" == true ]]; then
    sysctl --system
  else
    # Verify live values match even if file was unchanged
    if [[ "$(sysctl -n vm.swappiness)" != "100" || "$(sysctl -n vm.page-cluster)" != "0" || "$(sysctl -n vm.vfs_cache_pressure)" != "100" ]]; then
      sysctl --system
      CHANGED=true
    fi
  fi
}

main() {
  parse_args "$@"
  require_debian
  require_privileges

  print_snapshot "before"

  if [[ "$RUN_JOURNALD" == true ]]; then
    apply_journald
  fi
  if [[ "$RUN_ZRAM" == true ]]; then
    apply_zram_and_sysctl
  fi

  print_snapshot "after"

  if [[ "$CHECK_MODE" == true ]]; then
    log "Dry-run complete (no system changes made)."
  elif [[ "$CHANGED" == true ]]; then
    log "Baseline applied with changes."
  else
    log "Baseline already converged (no config changes required)."
  fi
}

main "$@"
