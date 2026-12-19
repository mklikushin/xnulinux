# SPDX-License-Identifier: GPL-2.0-only
"""Exercise KDK retry policy without fetching Apple tools."""
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, call, patch
from urllib.error import HTTPError, URLError

prepare = runpy.run_path(str(Path(__file__).resolve().parents[2] / "scripts/vm-xnu-kdk.py"))["prepare"]


@patch("time.sleep")
class KdkRetry(unittest.TestCase):
    def test_recovers(self, sleep):
        kdk = Mock(side_effect=[URLError(TimeoutError()), ConnectionResetError(), None])
        prepare(kdk)
        self.assertEqual(kdk.call_count, 3)
        self.assertEqual(sleep.call_args_list, [call(2), call(4)])

    def test_exhausted(self, sleep):
        kdk = Mock(side_effect=TimeoutError())
        with self.assertRaises(TimeoutError):
            prepare(kdk)
        self.assertEqual(kdk.call_count, 3)
        self.assertEqual(sleep.call_count, 2)

    def test_permanent_failure(self, sleep):
        for error in (HTTPError("url", 404, "missing", {}, None), SystemExit("sha256 differs")):
            with self.subTest(error=error), self.assertRaises(type(error)):
                prepare(Mock(side_effect=error))
        sleep.assert_not_called()
