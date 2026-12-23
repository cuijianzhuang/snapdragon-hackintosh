#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Offline tests for tools/cloud-mac/cloud_mac.py. Run anywhere:
    python3 tools/cloud-mac/test_cloud_mac.py
"""
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cloud_mac  # noqa: E402

REPO = Path(__file__).resolve().parents[2]


class VersionTest(unittest.TestCase):
    def test_ge(self):
        self.assertTrue(cloud_mac.version_ge("27.3", "27.3"))
        self.assertTrue(cloud_mac.version_ge("27.3.1", "27.3"))
        self.assertTrue(cloud_mac.version_ge("28.0", "27.3"))
        self.assertFalse(cloud_mac.version_ge("26.2", "27.3"))
        self.assertFalse(cloud_mac.version_ge("27.2.9", "27.3"))
        self.assertFalse(cloud_mac.version_ge("15.7", "27.3"))  # Scaleway default Sequoia


class ProfileTest(unittest.TestCase):
    def test_shared_macless_profiles(self):
        for name, build in (("27.3-26C62", "26C62"), ("27.3-26C60", "26C60")):
            path = REPO / "tools/macless" / f"macos-{name}.json"
            self.assertEqual(cloud_mac.profile_field(path, "buildid"), build)
            self.assertEqual(cloud_mac.profile_field(path, "version"), "27.3")
            self.assertTrue(cloud_mac.profile_field(path, "url").startswith(
                "https://updates.cdn-apple.com/"))
            self.assertGreater(int(cloud_mac.profile_field(path, "filesize")), 20_000_000_000)


class StageSkipTest(unittest.TestCase):
    def test_logic(self):
        stages = ["preflight", "deps", "ipsw"]
        self.assertTrue(cloud_mac.stage_should_run("deps", ["preflight"], [], stages))
        self.assertFalse(cloud_mac.stage_should_run("preflight", ["preflight"], [], stages))
        self.assertTrue(cloud_mac.stage_should_run("preflight", ["preflight"], ["preflight"], stages))
        self.assertFalse(cloud_mac.stage_should_run("ipsw", [], [], ["preflight"]))


class FixDataTest(unittest.TestCase):
    def test_section8_checklist(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "private/var/db/com.apple.xpc.launchd").mkdir(parents=True)
            (root / "Library/Preferences").mkdir(parents=True)
            # Simulate what mk-macvm-disk.sh leaves: hosted disables incl. bluetooth/audio.
            hosted = {label: True for label in
                      ["com.apple.watchdogd", "com.apple.bluetoothd", "com.apple.audio.coreaudiod"]}
            (root / "private/var/db/com.apple.xpc.launchd/disabled.plist").write_bytes(
                plistlib.dumps(hosted))
            summary = cloud_mac.fix_data_volume(root)
            disabled = plistlib.loads(
                (root / "private/var/db/com.apple.xpc.launchd/disabled.plist").read_bytes())
            self.assertEqual(disabled, {"com.apple.watchdogd": True})
            self.assertEqual(summary["disabled"], ["com.apple.watchdogd"])
            for rel in ("Library/Preferences/com.apple.windowserver.plist",
                        "Library/Preferences/.GlobalPreferences.plist"):
                keys = plistlib.loads((root / rel).read_bytes())
                self.assertEqual(keys, cloud_mac.WINDOWSERVER_KEYS)
            su = plistlib.loads(
                (root / "Library/Preferences/com.apple.SoftwareUpdate.plist").read_bytes())
            self.assertEqual(su, cloud_mac.SOFTWAREUPDATE_KEYS)
            # Idempotent.
            cloud_mac.fix_data_volume(root)
            disabled = plistlib.loads(
                (root / "private/var/db/com.apple.xpc.launchd/disabled.plist").read_bytes())
            self.assertEqual(disabled, {"com.apple.watchdogd": True})

    def test_rejects_non_data_root(self):
        with tempfile.TemporaryDirectory() as td:
            with self.assertRaises(ValueError):
                cloud_mac.fix_data_volume(td)


if __name__ == "__main__":
    unittest.main(verbosity=2)
