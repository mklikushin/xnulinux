#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Prepare DroidVM's stamped KDK headers before x12377, retrying network failures only."""
from http.client import IncompleteRead
import runpy
import sys
import time
from urllib.error import HTTPError, URLError


def prepare(kdk):
    for attempt in range(3):
        try:
            kdk()
            return
        except (URLError, TimeoutError, ConnectionError, IncompleteRead) as error:
            if isinstance(error, HTTPError) and error.code not in (408, 429, 500, 502, 503, 504):
                raise
            if attempt == 2:
                raise
            delay = 2 ** (attempt + 1)
            print(f"KDK download failed ({error}), retrying in {delay}s", file=sys.stderr)
            time.sleep(delay)


if __name__ == "__main__":
    # kdk() checks the lock stamp, verifies both downloads and stamps only after
    # extraction succeeds. The subsequent x12377 call reuses those headers.
    prepare(runpy.run_path("scripts/setup-env.py")["kdk"])
