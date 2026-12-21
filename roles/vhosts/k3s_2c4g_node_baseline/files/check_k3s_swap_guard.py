#!/usr/bin/env python3
"""Fail-closed safety guard executed before enabling zram swap on a K3s node.

Checks:
1. /sys/fs/cgroup is mounted as cgroup2 (when --require-cgroup-v2 is set).
2. K3s config file and systemd unit do not force kubelet fail-swap-on=true.
3. When k3s.service is active, live kubelet /proxy/configz explicitly reports
   kubeletconfig.failSwapOn === false (strict boolean).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import socket
import subprocess
import sys
from pathlib import Path
from typing import Any


def parse_bool_flag(raw: str) -> bool:
    normalized = raw.strip().lower()
    if normalized in {"1", "true", "yes", "on"}:
        return True
    if normalized in {"0", "false", "no", "off"}:
        return False
    raise argparse.ArgumentTypeError(f"invalid boolean value: {raw!r}")


def check_cgroup_v2(mounts_path: str = "/proc/self/mounts") -> tuple[bool, str]:
    path = Path(mounts_path)
    if not path.is_file():
        return False, f"cannot read mounts file: {mounts_path}"
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[1] == "/sys/fs/cgroup":
            fstype = parts[2]
            if fstype == "cgroup2":
                return True, "cgroup2 verified at /sys/fs/cgroup"
            return False, f"/sys/fs/cgroup is {fstype!r}, expected 'cgroup2'"
    return False, "/sys/fs/cgroup mount entry not found"


def load_yaml_if_available(config_path: Path) -> tuple[dict[str, Any] | None, str]:
    if not config_path.is_file():
        return None, ""
    text = config_path.read_text(encoding="utf-8", errors="replace")
    try:
        import yaml  # type: ignore
    except ImportError:
        return None, text
    parsed = yaml.safe_load(text)
    if parsed is None:
        return {}, text
    if not isinstance(parsed, dict):
        raise ValueError(f"{config_path} must be a YAML mapping, got {type(parsed).__name__}")
    return parsed, text


def extract_node_name(parsed: dict[str, Any] | None, raw_text: str) -> str:
    if parsed and isinstance(parsed.get("node-name"), str) and parsed["node-name"].strip():
        return parsed["node-name"].strip()
    match = re.search(r"^\s*node-name\s*:\s*['\"]?([^'\"\s#]+)", raw_text, re.MULTILINE)
    if match:
        return match.group(1).strip()
    return socket.gethostname()


def inspect_k3s_config_for_fail_swap_on(
    parsed: dict[str, Any] | None,
    raw_text: str,
    source_label: str,
) -> tuple[bool, str]:
    if parsed is not None:
        kubelet_args = parsed.get("kubelet-arg", [])
        if isinstance(kubelet_args, str):
            kubelet_args = [kubelet_args]
        if isinstance(kubelet_args, list):
            for arg in kubelet_args:
                if not isinstance(arg, str):
                    continue
                if re.search(r"(^|--|\s)fail-swap-on\s*[=:]\s*true(\s|$)", arg, re.IGNORECASE):
                    return False, f"{source_label} sets kubelet fail-swap-on=true ({arg!r})"
    if raw_text:
        if re.search(r"fail-swap-on\s*[=:]\s*true\b", raw_text, re.IGNORECASE):
            return False, f"{source_label} contains fail-swap-on=true"
        if re.search(r"\bfailSwapOn\s*:\s*true\b", raw_text, re.IGNORECASE):
            return False, f"{source_label} contains failSwapOn: true"
    return True, f"{source_label} does not force failSwapOn=true"


def run_cmd(argv: list[str], timeout: int) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def verify_live_kubelet_configz(
    k3s_bin: str,
    node_name: str,
    timeout: int,
) -> tuple[bool, str]:
    raw_path = f"/api/v1/nodes/{node_name}/proxy/configz"
    try:
        proc = run_cmd([k3s_bin, "kubectl", "get", "--raw", raw_path], timeout=timeout)
    except FileNotFoundError:
        return False, f"k3s binary not found at {k3s_bin}"
    except subprocess.TimeoutExpired:
        return False, f"timed out querying live kubelet configz ({raw_path}) after {timeout}s"

    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout).strip()
        return False, f"failed querying {raw_path} (rc={proc.returncode}): {err}"

    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        return False, f"invalid JSON from {raw_path}: {exc}"

    kubelet_cfg = payload.get("kubeletconfig")
    if not isinstance(kubelet_cfg, dict):
        return False, f"missing kubeletconfig object in {raw_path}"

    fail_swap_on = kubelet_cfg.get("failSwapOn")
    if fail_swap_on is not False:
        return (
            False,
            f"live kubeletconfig.failSwapOn is {fail_swap_on!r}, expected strict boolean False",
        )

    memory_swap = kubelet_cfg.get("memorySwap", {})
    return (
        True,
        f"live kubeletconfig verified for node {node_name}: failSwapOn=false, memorySwap={json.dumps(memory_swap)}",
    )


def check_k3s_service_state(service_name: str, timeout: int) -> tuple[bool, str]:
    try:
        active_proc = run_cmd(["systemctl", "is-active", "--quiet", service_name], timeout=timeout)
        show_proc = run_cmd(
            ["systemctl", "show", "-p", "ExecStart", "--value", service_name],
            timeout=timeout,
        )
    except FileNotFoundError:
        return False, ""
    except subprocess.TimeoutExpired:
        return False, "timeout"
    exec_start = show_proc.stdout.strip() if show_proc.returncode == 0 else ""
    return active_proc.returncode == 0, exec_start


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify K3s node is safe for zram swap.")
    parser.add_argument("--require-cgroup-v2", type=parse_bool_flag, default=True)
    parser.add_argument("--require-fail-swap-on-false", type=parse_bool_flag, default=True)
    parser.add_argument("--k3s-config", default="/etc/rancher/k3s/config.yaml")
    parser.add_argument("--k3s-service", default="k3s.service")
    parser.add_argument("--k3s-bin", default="/usr/local/bin/k3s")
    parser.add_argument("--node-name", default="")
    parser.add_argument("--timeout", type=int, default=15)
    parser.add_argument("--mounts-path", default="/proc/self/mounts")
    args = parser.parse_args(argv)

    checks: list[str] = []
    errors: list[str] = []

    if args.require_cgroup_v2:
        ok, msg = check_cgroup_v2(args.mounts_path)
        (checks if ok else errors).append(msg)

    if args.require_fail_swap_on_false:
        config_path = Path(args.k3s_config)
        parsed_cfg: dict[str, Any] | None = None
        raw_cfg = ""
        if config_path.is_file():
            try:
                parsed_cfg, raw_cfg = load_yaml_if_available(config_path)
            except ValueError as exc:
                errors.append(str(exc))
            else:
                ok, msg = inspect_k3s_config_for_fail_swap_on(
                    parsed_cfg,
                    raw_cfg,
                    str(config_path),
                )
                (checks if ok else errors).append(msg)
        else:
            checks.append(f"{config_path} not present (no static k3s failSwapOn override detected)")

        k3s_active, exec_start = check_k3s_service_state(args.k3s_service, args.timeout)
        if exec_start == "timeout":
            errors.append(f"timed out querying systemd state for {args.k3s_service}")
        elif exec_start:
            ok, msg = inspect_k3s_config_for_fail_swap_on(None, exec_start, f"{args.k3s_service} ExecStart")
            (checks if ok else errors).append(msg)

        if k3s_active:
            target_node = args.node_name.strip() or extract_node_name(parsed_cfg, raw_cfg)
            ok, msg = verify_live_kubelet_configz(args.k3s_bin, target_node, args.timeout)
            (checks if ok else errors).append(msg)
        elif exec_start != "timeout":
            checks.append(f"{args.k3s_service} is not active; skipped live kubelet configz query")

    for line in checks:
        print(f"OK: {line}")
    if errors:
        for line in errors:
            print(f"FAIL: {line}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
