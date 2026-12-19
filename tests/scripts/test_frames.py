# SPDX-License-Identifier: GPL-2.0-only
import io
import runpy
import struct
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace as Object
from unittest.mock import patch

HOSTED = Path(__file__).resolve().parents[2] / "tools/hosted"


class Frames(unittest.TestCase):
    def test_screenshot(self):
        class Dump(io.BytesIO):
            def read(self, n):
                if n == 16:
                    return struct.pack("<QII", next(sequence), 2, 1)
                return super().read(n)

        for pair in [(0, 0), (1, 1), (2, 4), (2, 2)]:
            sequence = iter(pair * 100)
            out = io.BytesIO()
            with patch("builtins.open", side_effect=[Dump(bytes(24)), out]), patch.object(sys, "argv", ["fb", "in", "out"]):
                # Compile before replacing open (runpy also uses open).
                if pair == (2, 2):
                    exec(SCREENSHOT, {})
                    self.assertTrue(out.getvalue().startswith(b"\x89PNG"))
                else:
                    with self.assertRaises(SystemExit):
                        exec(SCREENSHOT, {})

    def stream(self, device):
        session = Object(a=Object(width=1, height=1, fps=60, fb="fb"), closed=False, reads=0, pushed=0)
        pushes, copies = [], []
        now = 1.0

        class Mapping(bytearray):
            def __getitem__(self, key):
                copies.append(now)
                return bytes(super().__getitem__(key))

            def close(self):
                pass

        mm = Mapping(b"AAAA" + struct.pack("<QII", 2, 1, 1))

        def advance(delay):
            nonlocal now
            now += max(delay, 1e-9)
            if now >= 1.008:
                mm[:4] = b"BBBB"
                struct.pack_into("<Q", mm, 4, 4)
            if now >= 1.025:
                session.closed = True

        session.src = Object(emit=lambda _, data: pushes.append((now, data)))
        gst = Object(Buffer=Object(new_wrapped=bytes), FlowReturn=Object(OK=None))
        frames = runpy.run_path(str(HOSTED / "xnu-stream.py"))["Session"].frames
        with patch.dict(frames.__globals__, Gst=gst, time=Object(monotonic=lambda: now, sleep=advance),
                        mmap=Object(mmap=lambda *_args, **kw: mm, MAP_SHARED=1,
                        PROT_READ=1, ACCESS_READ=1)):
            with patch.dict(frames.__globals__, open=lambda *_: Object(fileno=lambda: 1, close=lambda: None),
                            stat=Object(S_ISCHR=lambda _: device)):
                frames(session)
        self.assertEqual([b for _, b in pushes], [b"AAAA", b"BBBB"])
        self.assertLessEqual(pushes[1][0], 1.019)
        return copies

    def test_file(self):
        self.stream(False)

    def test_device(self):
        self.assertEqual(len(self.stream(True)), 2)


SCREENSHOT = compile((HOSTED / "fb2png.py").read_text(), "fb2png.py", "exec")
unittest.main()
