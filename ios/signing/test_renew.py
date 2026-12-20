import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import renew


class NotificationTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        for mock in (patch.object(renew, "BASE", Path(folder.name)),
                     patch.object(renew.shutil, "which", return_value="/mock/terminal-notifier"),
                     patch.object(renew, "run")):
            mock.start()
            self.addCleanup(mock.stop)

    def test_manual_signing_errors(self):
        for diagnostic, reason in [
            ("error: No Accounts: Add a new account in Accounts settings.", "account"),
            ("error: Your session has expired. Please log in.", "account"),
            ("error: The Apple Developer Program License Agreement needs to be updated.", "agreement"),
        ]:
            with self.subTest(diagnostic=diagnostic), self.assertRaises(renew.ManualAction) as raised:
                renew.check_signing_errors(diagnostic)
            self.assertEqual(raised.exception.reason, reason)

    def test_transient_or_ambiguous_errors(self):
        for line in ("error: Communication with Apple failed: Operation timed out",
                     "error: No profiles for 'com.example' were found",
                     "error: Your team has no devices from which to generate a provisioning profile.",
                     "warning: No accounts: unrelated diagnostic"):
            renew.check_signing_errors(line)

    def test_same_problem_rearms_only_after_recovery(self):
        action = renew.ManualAction("account", "请登录 Xcode")
        renew.notify_once(action)
        renew.clear_notice("app")
        renew.notify_once(action)
        renew.run.assert_called_once()
        self.assertIn(str(action), renew.run.call_args.args)
        renew.clear_notice("account", "agreement")
        renew.notify_once(action)
        self.assertEqual(renew.run.call_count, 2)

    def test_notification_failure_can_retry(self):
        renew.run.side_effect = [subprocess.TimeoutExpired("notifier", 15), None]
        action = renew.ManualAction("account", "请登录 Xcode")
        renew.notify_once(action)
        renew.notify_once(action)
        self.assertEqual(renew.run.call_count, 2)
