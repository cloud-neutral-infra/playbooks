# k3s_2c4g_node_baseline

Single-responsibility host baseline role for 2 vCPU / 4 GiB Debian-family K3s nodes.

> Placement note: per `docs/repository-layout-spec.md` and `tests/test_repository_layout.py`,
> all host-native systemd/kernel tuning roles live under `roles/vhosts/` and generic entry
> playbooks live at the repository root (`k3s_2c4g_node_baseline.yml`).

## Scope & Responsibilities

1. **journald limits & cgroup memory bounds**
   - Renders `/etc/systemd/journald.conf.d/90-k3s-2c4g-limits.conf` (`SystemMaxUse=200M`,
     `RuntimeMaxUse=64M`, `MaxRetentionSec=7day`, `Compress=yes`).
   - Optionally renders `/etc/systemd/system/systemd-journald.service.d/90-memory-limits.conf`
     (`MemoryAccounting=yes`, `MemoryHigh=24M`, `MemoryMax=48M`).
   - Rotates and vacuums archived journals to `200M` / `7day` after reloading journald.
2. **zstd zram swap (with fail-closed K3s safety guard)**
   - Before touching swap or installing packages, executes `files/check_k3s_swap_guard.py`
     to verify:
     - `/sys/fs/cgroup` is mounted as `cgroup2` (`cgroup2fs`).
     - `/etc/rancher/k3s/config.yaml` and `k3s.service` `ExecStart` do not set `fail-swap-on=true`
       or `failSwapOn: true`.
     - When `k3s.service` is active, live kubelet `/proxy/configz` explicitly returns boolean
       `kubeletconfig.failSwapOn === false`.
   - Installs `systemd-zram-generator`, persists `/etc/modules-load.d/zram.conf`, loads `zram`,
     renders `/etc/systemd/zram-generator.conf` (`zram-size = min(ram / 2, 1536)`,
     `compression-algorithm = zstd`, `swap-priority = 100`), reloads systemd, and starts
     `systemd-zram-setup@zram0.service` / `dev-zram0.swap`.
   - Compression fallback: override `k3s_2c4g_node_baseline_zram.compression_algorithm: lz4`
     if a target kernel lacks `zstd`.
3. **VM sysctl tuning for zram**
   - Renders `/etc/sysctl.d/90-zram-swap.conf` (`vm.swappiness = 100`, `vm.page-cluster = 0`,
     `vm.vfs_cache_pressure = 100`) and applies via `sysctl --system` handler.

## K3s v1.37 + cgroup v2 Swap Behavior

- K3s defaults to `failSwapOn: false` and `memorySwap: {}` (pod cgroups default to `NoSwap`
  unless `LimitedSwap` is explicitly opted in).
- Enabling host `/dev/zram0` swap lets the kernel compress cold host/OS/control-plane pages in RAM
  without breaking kubelet startup or silently allowing arbitrary pod swap.
- Resizing or changing the compression algorithm on an **already active** `zram0` device is
  deliberately not performed automatically via `swapoff` on a live cluster node; apply those
  changes during a maintenance window or reboot.

## Input Variables

See [`defaults/main.yml`](defaults/main.yml) for all `k3s_2c4g_node_baseline_*` parameters.
No hostnames, public IPs, or environment-specific targets are hardcoded in this role.

## Usage

### Ansible (with dynamic CMDB or caller-supplied inventory)

```bash
ansible-playbook -i inventory/terraform_cmdb.py k3s_2c4g_node_baseline.yml --limit <node> --check --diff
ansible-playbook -i inventory/terraform_cmdb.py k3s_2c4g_node_baseline.yml --limit <node>
```

Selective execution with tags:

```bash
ansible-playbook -i inventory/terraform_cmdb.py k3s_2c4g_node_baseline.yml --limit <node> --tags journald
ansible-playbook -i inventory/terraform_cmdb.py k3s_2c4g_node_baseline.yml --limit <node> --tags zram,sysctl
```

### Standalone Shell Script (Debian 12)

```bash
scripts/apply-k3s-2c4g-baseline.sh --check
scripts/apply-k3s-2c4g-baseline.sh --journald-only
scripts/apply-k3s-2c4g-baseline.sh --zram-only
scripts/apply-k3s-2c4g-baseline.sh
```

## Acceptance Evidence

Verify after applying:

- `journalctl --disk-usage` (within `200M`)
- `systemctl show systemd-journald -p MemoryHigh -p MemoryMax`
- `swapon --show` (lists `/dev/zram0`, priority `100`)
- `zramctl` (algorithm `zstd`, disksize ~`1.5G`)
- `sysctl vm.swappiness vm.page-cluster vm.vfs_cache_pressure`
- `k3s kubectl get nodes` (node remains `Ready`)

## Rollback

To disable zram swap and restore defaults:

```bash
sudo swapoff /dev/zram0
sudo systemctl stop dev-zram0.swap systemd-zram-setup@zram0.service
sudo rm -f /etc/systemd/zram-generator.conf /etc/modules-load.d/zram.conf /etc/sysctl.d/90-zram-swap.conf
sudo systemctl daemon-reload
sudo sysctl -w vm.swappiness=60 vm.page-cluster=3 vm.vfs_cache_pressure=100
sudo sysctl --system
```

To remove journald drop-ins (vacuumed historical logs cannot be restored):

```bash
sudo rm -f /etc/systemd/journald.conf.d/90-k3s-2c4g-limits.conf
sudo rm -f /etc/systemd/system/systemd-journald.service.d/90-memory-limits.conf
sudo systemctl daemon-reload
sudo systemctl restart systemd-journald
```

## Idempotency & Prerequisites

- Requires Debian-family Linux with systemd and root/sudo privileges.
- `zram` kernel module must exist; `zstd_compress` (or `/proc/crypto` `zstd`) must exist when
  `compression_algorithm` is `zstd`.
- Safe to re-run repeatedly; config files trigger reload/restart handlers only when changed, and
  `zram0` activation skips starting if already present in `swapon --show`.
