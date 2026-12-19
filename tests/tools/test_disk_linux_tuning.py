#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Tests for tools/cloud/vm/disk_linux.py tuning lists and preference defaults."""
import importlib.util
from pathlib import Path
import unittest

DISK_LINUX = Path(__file__).resolve().parents[2] / 'tools' / 'cloud' / 'vm' / 'disk_linux.py'
spec = importlib.util.spec_from_file_location('disk_linux', DISK_LINUX)
disk_linux = importlib.util.module_from_spec(spec)
spec.loader.exec_module(disk_linux)


class DiskLinuxTuningTest(unittest.TestCase):
    def test_siriactionsd_stays_enabled(self):
        self.assertNotIn('com.apple.siriactionsd', disk_linux.TUNE_USER)

    def test_spotlight_user_agents_disabled_in_tuning(self):
        for label in (
            'com.apple.corespotlightd',
            'com.apple.spotlightknowledged',
            'com.apple.spotlightknowledged.updater',
            'com.apple.Spotlight',
        ):
            self.assertIn(label, disk_linux.TUNE_USER)

    def test_dock_and_widget_prefs_configured_in_stage(self):
        source = DISK_LINUX.read_text()
        self.assertIn("com.apple.dock.plist", source)
        self.assertIn("'persistent-apps': []", source)
        self.assertIn("'persistent-others': []", source)
        self.assertIn("'show-recents': False", source)
        self.assertIn("com.apple.WindowManager.plist", source)
        self.assertIn("'StandardHideWidgets': True", source)
        self.assertIn("'StageManagerHideWidgets': True", source)


if __name__ == '__main__':
    unittest.main()
