import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class CommonFail2banOptInGuardTest(unittest.TestCase):
    def test_disable_non_core_services_respects_fail2ban_opt_in(self):
        tasks = (ROOT / "roles/vhosts/common/tasks/disable_non_core_services.yml").read_text()
        self.assertIn(
            "not (item == 'fail2ban.service' and (common_fail2ban_enabled | default(false) | bool))",
            tasks,
        )

    def test_common_default_keeps_fail2ban_disabled_globally(self):
        defaults = (ROOT / "roles/vhosts/common/defaults/main.yml").read_text()
        self.assertIn("common_fail2ban_enabled: false", defaults)
        self.assertIn("- fail2ban.service", defaults)


if __name__ == "__main__":
    unittest.main()
