from pathlib import Path
import importlib.util
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
ROLE_DIR = ROOT / "roles" / "vhosts" / "k3s_2c4g_node_baseline"
PLAYBOOK = ROOT / "k3s_2c4g_node_baseline.yml"
SCRIPT = ROOT / "scripts" / "apply-k3s-2c4g-baseline.sh"


def load_guard_module():
    spec = importlib.util.spec_from_file_location(
        "check_k3s_swap_guard",
        ROLE_DIR / "files" / "check_k3s_swap_guard.py",
    )
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class K3s2c4gNodeBaselineTest(unittest.TestCase):
    def test_role_and_playbook_yaml_parse_cleanly(self):
        yaml_files = [PLAYBOOK, *sorted(ROLE_DIR.rglob("*.yml"))]
        self.assertGreaterEqual(len(yaml_files), 8)
        for path in yaml_files:
            with self.subTest(path=str(path.relative_to(ROOT))):
                data = yaml.safe_load(path.read_text(encoding="utf-8"))
                self.assertIsNotNone(data)

    def test_defaults_match_2c4g_baseline_contract(self):
        defaults = yaml.safe_load((ROLE_DIR / "defaults" / "main.yml").read_text(encoding="utf-8"))
        journald = defaults["k3s_2c4g_node_baseline_journald"]
        self.assertEqual(journald["system_max_use"], "200M")
        self.assertEqual(journald["runtime_max_use"], "64M")
        self.assertEqual(journald["max_retention_sec"], "7day")
        self.assertTrue(journald["compress"])
        self.assertEqual(journald["memory_high"], "24M")
        self.assertEqual(journald["memory_max"], "48M")
        self.assertEqual(journald["vacuum_size"], "200M")

        zram = defaults["k3s_2c4g_node_baseline_zram"]
        self.assertTrue(zram["enabled"])
        self.assertEqual(zram["size_mib"], 1536)
        self.assertEqual(zram["size_expr"], "min(ram / 2, 1536)")
        self.assertEqual(zram["compression_algorithm"], "zstd")
        self.assertEqual(zram["priority"], 100)
        self.assertEqual(zram["swap_device"], "/dev/zram0")

        sysctl = defaults["k3s_2c4g_node_baseline_sysctl"]["params"]
        self.assertEqual(sysctl["vm.swappiness"], 100)
        self.assertEqual(sysctl["vm.page-cluster"], 0)
        self.assertEqual(sysctl["vm.vfs_cache_pressure"], 100)

        guard = defaults["k3s_2c4g_node_baseline_k3s_swap_guard"]
        self.assertTrue(guard["require_cgroup_v2"])
        self.assertTrue(guard["require_fail_swap_on_false"])

        prune = defaults["k3s_2c4g_node_baseline_image_prune"]
        self.assertTrue(prune["enabled"])
        self.assertEqual(prune["script_path"], "/usr/local/sbin/k3s-image-prune")
        self.assertEqual(prune["timer_path"], "/etc/systemd/system/k3s-image-prune.timer")
        self.assertEqual(prune["on_calendar"], "*-*-* 04:15:00")
        self.assertEqual(prune["randomized_delay_sec"], "15m")
        self.assertEqual(prune["timeout_start_sec"], 300)

    def test_no_hardcoded_prod_host_or_ip(self):
        targets = [PLAYBOOK, SCRIPT, *sorted(ROLE_DIR.rglob("*"))]
        for path in targets:
            if not path.is_file():
                continue
            text = path.read_text(encoding="utf-8")
            with self.subTest(path=str(path.relative_to(ROOT))):
                self.assertNotIn("152.32.131.48", text)
                self.assertNotIn("prod-k3s-v6", text)

    def test_swap_guard_cgroup_and_config_checks(self):
        guard = load_guard_module()
        with tempfile.TemporaryDirectory() as tmpdir:
            mounts_v2 = Path(tmpdir) / "mounts_v2"
            mounts_v2.write_text("cgroup2 /sys/fs/cgroup cgroup2 rw,nosuid,nodev,noexec,relatime 0 0\n")
            ok, _ = guard.check_cgroup_v2(str(mounts_v2))
            self.assertTrue(ok)

            mounts_v1 = Path(tmpdir) / "mounts_v1"
            mounts_v1.write_text("tmpfs /sys/fs/cgroup tmpfs ro,nosuid,nodev,noexec,mode=755 0 0\n")
            ok, _ = guard.check_cgroup_v2(str(mounts_v1))
            self.assertFalse(ok)

        ok, _ = guard.inspect_k3s_config_for_fail_swap_on(
            {"kubelet-arg": ["fail-swap-on=true"]},
            "",
            "test-config",
        )
        self.assertFalse(ok)

        ok, _ = guard.inspect_k3s_config_for_fail_swap_on(
            {"node-name": "sample-node"},
            "node-name: sample-node\n",
            "test-config",
        )
        self.assertTrue(ok)

    def test_script_cli_help_and_invalid_flag(self):
        help_res = subprocess.run([str(SCRIPT), "--help"], capture_output=True, text=True, check=False)
        self.assertEqual(help_res.returncode, 0)
        self.assertIn("--journald-only", help_res.stdout)
        self.assertIn("--zram-only", help_res.stdout)

        bad_res = subprocess.run([str(SCRIPT), "--bogus"], capture_output=True, text=True, check=False)
        self.assertEqual(bad_res.returncode, 2)

        conflict_res = subprocess.run(
            [str(SCRIPT), "--journald-only", "--zram-only"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(conflict_res.returncode, 2)


if __name__ == "__main__":
    unittest.main()
