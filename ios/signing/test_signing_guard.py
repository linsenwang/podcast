# coding: utf-8
"""验证锁屏保护、续签时间和日志留存。"""
import datetime as dt
import os
import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import signing_guard as g


class GuardTests(unittest.TestCase):
    def test_console(self):
        for locked, uid, session_locked, expected in (
            (False, os.getuid(), False, True), (True, os.getuid(), False, False),
            (False, os.getuid(), True, False), (False, os.getuid()+1, False, False)):
            fake = {"IOConsoleLocked": locked, "IOConsoleUsers": [{
                "kCGSSessionOnConsoleKey": True, "kCGSSessionUserIDKey": uid,
                "CGSSessionScreenIsLocked": session_locked}]}
            with patch.object(g.subprocess, "check_output", return_value=plistlib.dumps(fake)):
                self.assertEqual(g.unlocked(), expected)
        with patch.object(g.subprocess, "check_output", return_value=b''):
            self.assertFalse(g.unlocked())

    def test_deadline(self):
        for hours, expected in [(73, False), (72, True), (24, True), (-1, True)]:
            self.assertEqual(g.due(dt.timedelta(hours=hours)), expected)

    def test_no_build_while_locked(self):
        with patch.object(g,"unlocked",return_value=False), patch.object(g.subprocess,"Popen") as start:
            with self.assertRaises(ValueError), g.signing_session(Path("."), print):
                self.fail()
            start.assert_not_called()

    def test_deferred(self):
        with tempfile.TemporaryDirectory() as td, patch.object(g.Path, "home", return_value=Path(td)):
            (Path(td)/"Library/Application Support").mkdir(parents=True)
            with patch.object(g, "unlocked", side_effect=[False,True,True]), patch.object(g.time,"sleep") as wait:
                with g.device_slot(True,lambda msg: None):
                    wait.assert_called_once_with(30)

    def test_history(self):
        with tempfile.TemporaryDirectory() as td, patch.object(g,"unlocked",return_value=True), patch.object(g.subprocess, "Popen") as process:
            base=Path(td)
            latest=base/"xcodebuild.log"
            latest.write_text("previous")
            process.return_value.__enter__.return_value.poll.return_value=None
            with g.signing_session(base,lambda msg: None):
                latest.write_text("new")
            self.assertEqual(latest.read_text(),"new")
            self.assertEqual(next((base/"build-logs").glob("*.log")).read_text(),"previous")
            process.return_value.__enter__.return_value.terminate.assert_called_once()


if __name__=="__main__":
    unittest.main()
