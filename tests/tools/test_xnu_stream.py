# SPDX-License-Identifier: GPL-2.0-only
import importlib.util
import os
import stat
import struct
import tempfile
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
STREAM_PATH = os.path.join(REPO, 'tools', 'hosted', 'xnu-stream.py')

spec = importlib.util.spec_from_file_location('xnu_stream', STREAM_PATH)
xnu_stream = importlib.util.module_from_spec(spec)
spec.loader.exec_module(xnu_stream)


class TestXnuStreamFb(unittest.TestCase):
    def test_resolve_fb_explicit_path_kept(self):
        self.assertEqual(xnu_stream.resolve_fb_path('/custom/fb.raw'), '/custom/fb.raw')

    def test_resolve_fb_auto_prefers_chrdev_when_readable(self):
        fake_st = mock.Mock(st_mode=stat.S_IFCHR | 0o660)
        with mock.patch.object(xnu_stream.os, 'stat', return_value=fake_st), \
             mock.patch.object(xnu_stream.os, 'access', return_value=True):
            self.assertEqual(xnu_stream.resolve_fb_path('auto'), '/dev/xnu-fb')
            self.assertEqual(xnu_stream.resolve_fb_path(''), '/dev/xnu-fb')

    def test_resolve_fb_auto_falls_back_when_missing_or_unreadable(self):
        with mock.patch.object(xnu_stream.os, 'stat', side_effect=FileNotFoundError):
            self.assertEqual(xnu_stream.resolve_fb_path('auto'), '/dev/shm/xnu-fb.raw')
        fake_st = mock.Mock(st_mode=stat.S_IFCHR | 0o660)
        with mock.patch.object(xnu_stream.os, 'stat', return_value=fake_st), \
             mock.patch.object(xnu_stream.os, 'access', return_value=False):
            self.assertEqual(xnu_stream.resolve_fb_path('auto'), '/dev/shm/xnu-fb.raw')

    def test_probe_fb_regular_file(self):
        with tempfile.NamedTemporaryFile() as f:
            f.write(b'\0' * (16 * 8 * 4))
            f.flush()
            self.assertEqual(xnu_stream.probe_fb(f.name, 16, 8), (False, 16, 8, 16 * 8 * 4))
            with self.assertRaises(ValueError):
                xnu_stream.probe_fb(f.name, 32, 8)

    def test_probe_fb_chrdev_uses_ioctl_geometry(self):
        fake_st = mock.Mock(st_mode=stat.S_IFCHR | 0o660, st_size=0)

        def fake_ioctl(fd, cmd, buf, mutate):
            self.assertEqual(cmd, xnu_stream.XNU_FB_GET_INFO)
            self.assertTrue(mutate)
            buf[:] = struct.pack('<IIIIQQ', 2560, 1600, 2560 * 4, 0, 2560 * 1600 * 4, 42)
            return 0

        with mock.patch.object(xnu_stream.os, 'stat', return_value=fake_st), \
             mock.patch.object(xnu_stream.os, 'open', return_value=99), \
             mock.patch.object(xnu_stream.os, 'close') as mock_close, \
             mock.patch.object(xnu_stream.fcntl, 'ioctl', side_effect=fake_ioctl):
            res = xnu_stream.probe_fb('/dev/xnu-fb', 1280, 800)
            self.assertEqual(res, (True, 2560, 1600, 2560 * 1600 * 4))
            mock_close.assert_called_once_with(99)

    def test_pick_offer_payload_and_ice_uris(self):
        sdp = 'v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 102 104\r\na=rtpmap:102 H264/90000\r\na=fmtp:102 profile-level-id=42e01f;packetization-mode=1\r\n'
        self.assertEqual(xnu_stream.pick_offer_payload(sdp, 'h264'), 102)
        turns, stuns = xnu_stream.gst_ice_uris([{'urls': ['turn:relay.example:3478?transport=udp', 'stun:stun.example:3478'], 'username': 'u', 'credential': 'p'}])
        self.assertEqual(turns, ['turn://u:p@relay.example:3478?transport=udp'])
        self.assertEqual(stuns, ['stun://stun.example:3478'])


if __name__ == '__main__':
    unittest.main()
