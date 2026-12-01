#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Stream the hosted macOS screen from the Linux host over WebRTC, and take the viewer's pointer and keys back.

The screen is read either zero-copy from xnu.ko's /dev/xnu-fb device (works with fb_dump_ms=0, auto-selected when
present) or from a raw fb_dump file (e.g. /dev/shm/xnu-fb.raw with an 8-byte seqlock trailer), encoded on the host
(H.264 or VP8) and pushed to one browser; input comes back on a data channel and goes to XnuInput (input_in), as
tools/hosted/xnu-input.py writes it. macOS takes no part: no Screen Sharing, no capture in the guest.

    xnu-stream.py [--fb auto|/dev/xnu-fb|/dev/shm/xnu-fb.raw] [--screen 1280x800] [--input /var/tmp/xnu-input] [--fps 60]
                  [--http 127.0.0.1:8555] [--media-port 8556] [--advertise 127.0.0.1] [--codec h264|vp8] [--kbps 8000]

The page is http://<--http>/. With the default --advertise 127.0.0.1 the media goes over TCP to one of the eight ports
from --media-port up, for an ssh tunnel and no firewall change:
    ssh -N -L 8555:127.0.0.1:8555 $(for p in 8556 8557 8558 8559 8560 8561 8562 8563; do echo -L $p:<host address>:$p; done) host
then open http://127.0.0.1:8555/. --advertise <public address> offers UDP (and TCP) on those ports there instead: they
must be open to the viewer, and the page needs its own access control before they are.

Needs GStreamer 1.20 or later with webrtcbin, libnice, x264enc or vp8enc, and the Python bindings (Ubuntu:
gstreamer1.0-plugins-{base,good,bad,ugly} gstreamer1.0-nice gir1.2-gst-plugins-bad-1.0 python3-gst-1.0).

A modifier is let go when the browser no longer reports it down or the page loses the keyboard (a system shortcut that
takes the keyboard away never sends the key-up). Shortcuts the browser or the viewer's system keeps for itself (Command-W,
Command-Tab) do not reach the page.

Not done yet: the pointer's image (macOS gives it as a layer of its own, which is not in the dump: the page shows the
browser's pointer, so it moves at once), and frames are read while the display may be writing them (a torn frame now
and then). The page connects again by itself when the streamer or the hosted system restarts.
"""
import argparse, base64, fcntl, hashlib, hmac, json, mmap, os, select, signal, socket, stat, struct, subprocess, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GLib = Gst = GstSdp = GstWebRTC = None

XNU_FB_DEV = '/dev/xnu-fb'
XNU_FB_DEFAULT_FILE = '/dev/shm/xnu-fb.raw'
XNU_FB_GET_INFO = (2 << 30) | (32 << 16) | (ord('F') << 8) | 1  # _IOR('F', 1, struct xnu_fb_info)


def _load_gst():
    global GLib, Gst, GstSdp, GstWebRTC
    if Gst is not None:
        return
    import gi
    gi.require_version('Gst', '1.0'); gi.require_version('GstWebRTC', '1.0'); gi.require_version('GstSdp', '1.0')
    from gi.repository import GLib as _GLib, Gst as _Gst, GstSdp as _GstSdp, GstWebRTC as _GstWebRTC  # noqa: E402
    GLib, Gst, GstSdp, GstWebRTC = _GLib, _Gst, _GstSdp, _GstWebRTC


def resolve_fb_path(fb_arg):
    """Resolve --fb: prefer zero-copy /dev/xnu-fb when present and readable, else fall back to /dev/shm/xnu-fb.raw."""
    if fb_arg and fb_arg != 'auto':
        return fb_arg
    try:
        st = os.stat(XNU_FB_DEV)
        if stat.S_ISCHR(st.st_mode) and os.access(XNU_FB_DEV, os.R_OK):
            return XNU_FB_DEV
    except OSError:
        pass
    return XNU_FB_DEFAULT_FILE


def probe_fb(path, width, height):
    """Inspect a framebuffer source; returns (is_chrdev, width, height, size_bytes)."""
    st = os.stat(path)
    if stat.S_ISCHR(st.st_mode):
        fd = os.open(path, os.O_RDONLY)
        try:
            buf = bytearray(32)
            fcntl.ioctl(fd, XNU_FB_GET_INFO, buf, True)
            w, h, _stride, _flags, size, _seq = struct.unpack('<IIIIQQ', buf)
        finally:
            os.close(fd)
        if w == 0 or h == 0 or size < w * h * 4:
            raise ValueError('%s returned invalid framebuffer geometry %dx%d (size %d)' % (path, w, h, size))
        return True, w, h, w * h * 4
    need = width * height * 4
    if st.st_size < need:
        raise ValueError('%s is smaller than a %dx%d screen: is the hosted system up, with xnu.ko fb_dump=%s?' % (path, width, height, path))
    return False, width, height, need

EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES, BTN_TOUCH = 0x0b, 0x0c, 0x14a
BUTTONS = {0: 0x110, 1: 0x112, 2: 0x111}   # the browser's button numbers: left, middle, right
CODES = {  # KeyboardEvent.code -> Linux key code (input-event-codes.h)
    'Escape': 1, 'Minus': 12, 'Equal': 13, 'Backspace': 14, 'Tab': 15, 'BracketLeft': 26, 'BracketRight': 27, 'Enter': 28,
    'ControlLeft': 29, 'Semicolon': 39, 'Quote': 40, 'Backquote': 41, 'ShiftLeft': 42, 'Backslash': 43, 'Comma': 51,
    'Period': 52, 'Slash': 53, 'ShiftRight': 54, 'AltLeft': 56, 'Space': 57, 'CapsLock': 58, 'F11': 87, 'F12': 88,
    'ControlRight': 97, 'AltRight': 100, 'Home': 102, 'ArrowUp': 103, 'PageUp': 104, 'ArrowLeft': 105, 'ArrowRight': 106,
    'End': 107, 'ArrowDown': 108, 'PageDown': 109, 'Delete': 111, 'MetaLeft': 125, 'MetaRight': 126,
    **{'Digit' + d: 2 + i for i, d in enumerate('1234567890')},
    **{'F%d' % (i + 1): 59 + i for i in range(10)},
}
MODIFIERS = ((1, (125, 126)), (2, (29, 97)), (4, (56, 100)), (8, (42, 54)))   # the page's bits: meta, control, alt, shift
for row, start in (('QWERTYUIOP', 16), ('ASDFGHJKL', 30), ('ZXCVBNM', 44)):
    for i, ch in enumerate(row):
        CODES['Key' + ch] = start + i


class Input:
    """Pointer and keys to XnuInput: Linux evdev records appended to xnu.ko's input_in."""
    def __init__(self, path):
        self.out = open(path, 'ab', buffering=0)
        self.held = set()
        self.touch, self.sx, self.sy = False, 0.0, 0.0

    def send(self, *events):
        self.out.write(b''.join(struct.pack('<HHi', *e) for e in events) + struct.pack('<HHi', EV_SYN, 0, 0))

    def message(self, m):
        t = m.get('t')
        if t == 'release':   # the page lost the keyboard (another window, another tab): nothing stays down
            self.release_all()
            return
        if 'mods' in m:      # the modifiers the browser says are down: one whose key-up never came is let go
            for bit, codes in MODIFIERS:
                if not int(m['mods']) & bit:
                    for code in codes:
                        if code in self.held:
                            self.key(code, False)
        if t == 'm':     # pointer at x, y, each 0..1 of the screen
            x, y = (min(max(float(m[k]), 0.0), 1.0) for k in ('x', 'y'))
            self.send((EV_ABS, 0, int(x * 32767)), (EV_ABS, 1, int(y * 32767)))
        elif t == 'b' and m.get('b') in BUTTONS:
            self.key(BUTTONS[m['b']], bool(m.get('d')))
        elif t == 'k' and m.get('c') in CODES:
            self.key(CODES[m['c']], bool(m.get('d')))
        elif t == 's':   # scrolling by pixels (y down, x right): XnuInput's scroll service, 120 units a line of 40 pixels
            if m.get('g') and not self.touch:
                self.touch = True
                self.send((EV_KEY, BTN_TOUCH, 1))          # a gesture begins (only for a page opened with ?gestures=1)
            self.sx += float(m.get('x', 0)) * 3
            self.sy += float(m.get('y', 0)) * 3
            x, y = int(self.sx), int(self.sy)
            self.sx -= x; self.sy -= y
            events = [(EV_REL, c, v) for c, v in ((REL_HWHEEL_HI_RES, x), (REL_WHEEL_HI_RES, y)) if v]
            if events:
                self.send(*events)
        elif t == 'se':  # the fingers left: the gesture ends
            self.end_scroll()
        elif t == 'w':   # wheel notches: y up positive, x right positive
            events = [(EV_REL, c, int(v)) for c, v in ((8, m.get('y', 0)), (6, m.get('x', 0))) if int(v)]
            if events:
                self.send(*events)

    def end_scroll(self):
        if self.touch:
            self.touch = False
            self.sx = self.sy = 0.0
            self.send((EV_KEY, BTN_TOUCH, 0))

    def key(self, code, down):
        (self.held.add if down else self.held.discard)(code)
        self.send((EV_KEY, code, 1 if down else 0))

    def release_all(self):   # the viewer went away with keys or buttons down
        self.end_scroll()
        for code in sorted(self.held):
            self.send((EV_KEY, code, 0))
        self.held.clear()


KEEP = []


def turn_credentials(secret_file, ttl=600):
    """RFC 5766 / coturn time-limited HMAC-SHA1 REST credentials (never static passwords)."""
    secret = open(secret_file, 'r').read().strip().encode('utf-8')
    username = '%d:xnu' % (int(time.time()) + ttl)
    cred = base64.b64encode(hmac.new(secret, username.encode('utf-8'), hashlib.sha1).digest()).decode('ascii')
    return username, cred


def gst_ice_uris(ice_servers):
    """Convert browser RTCIceServer dicts into GStreamer webrtcbin turn:// / stun:// URIs."""
    turn_uris, stun_uris = [], []
    for srv in ice_servers or []:
        if not isinstance(srv, dict):
            continue
        urls = srv.get('urls', [])
        if isinstance(urls, str):
            urls = [urls]
        user = str(srv.get('username') or '')
        cred = str(srv.get('credential') or '')
        for raw in urls:
            if not isinstance(raw, str):
                continue
            if raw.startswith(('turn:', 'turns:')):
                scheme, rest = raw.split(':', 1)
                rest = rest.lstrip('/')
                auth = '%s:%s@' % (urllib.parse.quote(user, safe=''), urllib.parse.quote(cred, safe='')) if user else ''
                turn_uris.append('%s://%s%s' % (scheme, auth, rest))
            elif raw.startswith('stun:'):
                rest = raw.split(':', 1)[1].lstrip('/')
                stun_uris.append('stun://%s' % rest)
    return turn_uris, stun_uris


def pick_offer_payload(remote_offer, codec):
    """Pick the browser offer's matching RTP payload type for H264 (preferring constrained-baseline 42e0/4200) or VP8."""
    if not remote_offer:
        return 96
    want = 'VP8' if codec == 'vp8' else 'H264'
    pts = []
    fmtp = {}
    in_video = False
    for raw in remote_offer.replace('\r\n', '\n').split('\n'):
        if raw.startswith('m='):
            in_video = raw.startswith('m=video ')
            continue
        if not in_video:
            continue
        if raw.startswith('a=rtpmap:'):
            rest = raw[9:].split(' ', 1)
            if len(rest) == 2 and rest[0].isdigit() and rest[1].upper().startswith(want + '/90000'):
                pts.append(int(rest[0]))
        elif raw.startswith('a=fmtp:'):
            rest = raw[7:].split(' ', 1)
            if len(rest) == 2 and rest[0].isdigit():
                fmtp[int(rest[0])] = rest[1].lower()
    if not pts:
        return 96
    if want == 'H264':
        for prefix in ('profile-level-id=42e0', 'profile-level-id=4200'):
            for pt in pts:
                if prefix in fmtp.get(pt, '') and 'packetization-mode=1' in fmtp.get(pt, ''):
                    return pt
        for pt in pts:
            if 'packetization-mode=1' in fmtp.get(pt, ''):
                return pt
    return pts[0]


MEDIA_PORTS = 8


class Session:
    """One viewer: the screen into an encoder into webrtcbin, the input channel back."""
    def __init__(self, a, inp, remote_offer=None, extra_ice_servers=None):
        self.a, self.input, self.closed = a, inp, False
        self.remote_offer = remote_offer
        self.pushed = self.reads = 0
        self.started = time.time()
        self.channel = None
        self.use_turn_relay = False
        w, h = a.width, a.height
        pt = pick_offer_payload(remote_offer, a.codec)
        if a.codec == 'vp8':
            enc = ('vp8enc deadline=1 cpu-used=10 threads=3 error-resilient=default keyframe-max-dist=600 end-usage=cbr '
                   'target-bitrate=%d lag-in-frames=0 ! rtpvp8pay pt=%d ! application/x-rtp,media=video,encoding-name=VP8,clock-rate=90000,payload=%d'
                   % (a.kbps * 1000, pt, pt))
        else:
            enc = ('x264enc tune=zerolatency speed-preset=ultrafast bitrate=%d key-int-max=600 bframes=0 threads=3 sliced-threads=true ! '
                   'video/x-h264,profile=constrained-baseline ! rtph264pay pt=%d config-interval=-1 aggregate-mode=zero-latency ! '
                   'application/x-rtp,media=video,encoding-name=H264,clock-rate=90000,payload=%d' % (a.kbps, pt, pt))
        self.pipe = Gst.parse_launch(
            'appsrc name=src is-live=true format=time do-timestamp=true block=false max-buffers=2 leaky-type=downstream '
            'caps=video/x-raw,format=BGRx,width=%d,height=%d,framerate=%d/1 ! videoconvert n-threads=2 ! video/x-raw,format=I420 ! '
            '%s ! webrtcbin name=wb bundle-policy=max-bundle' % (w, h, a.fps, enc))
        self.src, self.wb = self.pipe.get_by_name('src'), self.pipe.get_by_name('wb')
        ice = self.wb.get_property('ice-agent')
        KEEP.append(ice)   # webrtcbin holds it by a floating reference, which the binding takes: never let go of it here
        self.turn_ice = None
        dyn_turns, dyn_stuns = gst_ice_uris(extra_ice_servers)
        if dyn_turns:
            self.use_turn_relay = True
            udp_turns = [u for u in dyn_turns if 'transport=tcp' not in u]
            use_turns = udp_turns or dyn_turns
            ice.set_property('ice-udp', True); ice.set_property('ice-tcp', not udp_turns)
            self.wb.set_property('ice-transport-policy', GstWebRTC.WebRTCICETransportPolicy.RELAY)
            for uri in use_turns:
                self.wb.emit('add-turn-server', uri)
        elif a.turn_server:
            self.use_turn_relay = True
            u, c = turn_credentials(a.turn_secret_file)
            turn_local = a.turn_local or a.turn_server
            uri = 'turn://%s:%s@%s?transport=udp' % (urllib.parse.quote(u, safe=''), urllib.parse.quote(c, safe=''), turn_local)
            ice.set_property('ice-udp', True); ice.set_property('ice-tcp', False)
            self.wb.set_property('ice-transport-policy', GstWebRTC.WebRTCICETransportPolicy.RELAY)
            self.wb.emit('add-turn-server', uri)
            self.turn_ice = [{
                'urls': ['turn:%s?transport=udp' % a.turn_server, 'turn:%s?transport=tcp' % a.turn_server],
                'username': u, 'credential': c,
            }]
        else:
            if dyn_stuns:
                self.wb.set_property('stun-server', dyn_stuns[0])
            # A few ports, not one: the connections of a viewer that just left keep its port for a minute (TIME_WAIT), and
            # the next viewer's listener could not bind it (no candidate was ever gathered: "no offer" for a minute).
            ice.set_property('min-rtp-port', a.media_port); ice.set_property('max-rtp-port', a.media_port + MEDIA_PORTS - 1)
            ice.set_property('ice-tcp', True); ice.set_property('ice-udp', a.advertise != '127.0.0.1' or bool(dyn_stuns))
        self.offer, self.offered, self.gathered = None, threading.Event(), threading.Event()
        if not remote_offer:
            self.wb.connect('on-negotiation-needed', self.negotiate)
        else:
            self.wb.connect('on-data-channel', self.on_data_channel)
        self.wb.connect('notify::ice-gathering-state', self.gathering)
        self.wb.connect('notify::connection-state', self.state)
        self.pipe.set_state(Gst.State.READY)
        if not remote_offer:
            self.channel = self.wb.emit('create-data-channel', 'input', None)
            if self.channel:
                self.channel.connect('on-message-string', self.on_message)
        self.pipe.set_state(Gst.State.PLAYING)
        if remote_offer:
            GLib.idle_add(self.accept_offer, remote_offer)
        threading.Thread(target=self.frames, daemon=True).start()

    def on_data_channel(self, _wb, channel):
        self.channel = channel
        channel.connect('on-message-string', self.on_message)

    def accept_offer(self, sdp):
        res, msg = GstSdp.SDPMessage.new_from_text(sdp)
        if res != GstSdp.SDPResult.OK:
            print('bad remote offer SDP', file=sys.stderr, flush=True)
            self.offered.set(); self.gathered.set()
            return False
        desc = GstWebRTC.WebRTCSessionDescription.new(GstWebRTC.WebRTCSDPType.OFFER, msg)
        def on_remote_set(_p):
            def on_answer_created(promise):
                reply = promise.get_reply()
                ans = reply.get_value('answer') if reply and reply.has_field('answer') else None
                if ans is None:
                    print('no answer:', reply.to_string() if reply else promise.wait(), file=sys.stderr, flush=True)
                    self.offered.set(); self.gathered.set()
                    return
                self.wb.emit('set-local-description', ans, Gst.Promise.new())
                self.offered.set()
            self.wb.emit('create-answer', None, Gst.Promise.new_with_change_func(on_answer_created))
        self.wb.emit('set-remote-description', desc, Gst.Promise.new_with_change_func(on_remote_set))
        return False

    def add_ice_candidate(self, cand_obj):
        if not isinstance(cand_obj, dict):
            return
        cand = cand_obj.get('candidate')
        if not isinstance(cand, str) or not cand:
            return
        mline = int(cand_obj.get('sdpMLineIndex') or 0)
        self.wb.emit('add-ice-candidate', mline, cand)

    def negotiate(self, wb):
        def created(promise):
            reply = promise.get_reply()
            offer = reply.get_value('offer') if reply and reply.has_field('offer') else None
            if offer is None:
                print('no offer:', reply.to_string() if reply else promise.wait(), file=sys.stderr, flush=True)
                return
            wb.emit('set-local-description', offer, Gst.Promise.new())
            self.offered.set()
        wb.emit('create-offer', None, Gst.Promise.new_with_change_func(lambda p: created(p)))

    def gathering(self, wb, _):
        if wb.get_property('ice-gathering-state') == GstWebRTC.WebRTCICEGatheringState.COMPLETE:
            self.gathered.set()

    def state(self, wb, _):
        s = wb.get_property('connection-state')
        print('viewer:', s.value_nick, file=sys.stderr, flush=True)
        if s in (GstWebRTC.WebRTCPeerConnectionState.FAILED, GstWebRTC.WebRTCPeerConnectionState.CLOSED,
                 GstWebRTC.WebRTCPeerConnectionState.DISCONNECTED):
            GLib.idle_add(self.close)

    def local_offer(self):
        """The local SDP (offer or answer) once every candidate is in it, with reachable addresses."""
        if not self.offered.wait(10) or not self.gathered.wait(10):
            print('no local sdp after 10 s: offered %s, candidates gathered %s' % (self.offered.is_set(), self.gathered.is_set()), file=sys.stderr, flush=True)
            return None
        desc = self.wb.get_property('local-description')
        if desc is None:
            return None
        sdp, a, out = desc.sdp.as_text(), self.a, []
        for line in sdp.split('\r\n'):
            if line.startswith('a=candidate:'):
                f = line.split(' ')
                if self.use_turn_relay:
                    if 'typ' not in f or f[f.index('typ') + 1] != 'relay':
                        continue                  # relay-only: VM makes outbound UDP only, no host IP exposed
                else:
                    if f[4] != a.host_ip:
                        continue                  # one interface: the one the tunnel or the public address leads to
                    tcp = f[2].lower() == 'tcp'
                    if a.advertise == '127.0.0.1' and not (tcp and 'passive' in f):
                        continue                  # through an ssh tunnel: the viewer connects to our TCP port
                    if tcp and 'passive' not in f:
                        continue
                    f[4] = a.advertise
                    line = ' '.join(f)
            out.append(line)
        return '\r\n'.join(out)

    def answer(self, sdp):
        res, msg = GstSdp.SDPMessage.new_from_text(sdp)
        if res != GstSdp.SDPResult.OK:
            return False
        desc = GstWebRTC.WebRTCSessionDescription.new(GstWebRTC.WebRTCSDPType.ANSWER, msg)
        self.wb.emit('set-remote-description', desc, Gst.Promise.new())
        return True

    def on_message(self, _channel, text):
        try:
            self.input.message(json.loads(text))
        except (ValueError, KeyError, TypeError):
            pass

    def frames(self):
        """Poll the framebuffer every 2 ms so sparse keystrokes/clicks push immediately, while capping
        continuous pushes at --fps (plus a keepalive every 0.5 s while the screen is still). Supports both
        zero-copy /dev/xnu-fb (works with fb_dump_ms=0) and raw fb_dump files with an 8-byte seqlock trailer."""
        a, size = self.a, self.a.width * self.a.height * 4
        f = open(a.fb, 'rb')
        st = os.fstat(f.fileno())
        is_chr = stat.S_ISCHR(st.st_mode)
        if is_chr:
            mm = mmap.mmap(f.fileno(), size, mmap.MAP_SHARED, mmap.PROT_READ)
        else:
            fsize = st.st_size
            mm = mmap.mmap(f.fileno(), size + 8 if fsize >= size + 8 else size, access=mmap.ACCESS_READ)
        last, last_seq, last_push, poll, min_gap = None, 0, 0.0, 0.002, 1.0 / a.fps
        while not self.closed:
            t = time.monotonic()
            if not is_chr and len(mm) < size + 8 and os.fstat(f.fileno()).st_size >= size + 8:
                mm.close()
                mm = mmap.mmap(f.fileno(), size + 8, access=mmap.ACCESS_READ)
            since = t - last_push
            cur = None
            if is_chr:
                cur = mm[:size]
            elif len(mm) >= size + 8:
                for _ in range(6):
                    s1 = struct.unpack_from('<Q', mm, size)[0]
                    if s1 == 0:
                        cur = mm[:size]
                        break
                    if s1 & 1:
                        time.sleep(0.0005)
                        continue
                    if s1 == last_seq and last is not None and since <= 0.5:
                        break
                    buf = mm[:size]
                    s2 = struct.unpack_from('<Q', mm, size)[0]
                    if s1 == s2:
                        cur, last_seq = buf, s1
                        break
                    time.sleep(0.0005)
            else:
                cur = mm[:size]
            self.reads += 1
            if cur is not None and ((cur != last and since >= min_gap) or since > 0.5):
                last, last_push = cur, t
                if self.src.emit('push-buffer', Gst.Buffer.new_wrapped(cur)) != Gst.FlowReturn.OK and not self.closed:
                    break
                self.pushed += 1
            elif cur is None and last is not None and since > 0.5:
                last_push = t
                if self.src.emit('push-buffer', Gst.Buffer.new_wrapped(last)) != Gst.FlowReturn.OK and not self.closed:
                    break
                self.pushed += 1
            time.sleep(max(0.0, poll - (time.monotonic() - t)))
        mm.close(); f.close()

    def close(self, replaced=False):
        if not self.closed:
            self.closed = True
            if replaced and self.channel:
                try:
                    self.channel.emit('send-string', json.dumps({'t': 'replaced'}))
                    time.sleep(0.05)
                except Exception:
                    pass
            self.input.release_all()
            self.pipe.set_state(Gst.State.NULL)
            os._exit(0)   # a viewer is a process: its ports and its encoder go with it
        return False


PAGE = r'''<!doctype html><meta charset=utf-8><title>xnulinux</title>
<style>html,body{margin:0;height:100%;background:#111;color:#bbb;font:13px system-ui;overflow:hidden}
video{position:absolute;inset:0;margin:auto;max-width:100%;max-height:100%;outline:none}
#s{position:fixed;left:8px;bottom:6px;background:#000a;padding:2px 6px;border-radius:4px;pointer-events:none}</style>
<video id=v autoplay muted playsinline tabindex=0></video><div id=s>connecting</div>
<script>
const v = document.getElementById('v'), s = document.getElementById('s');
let pc, ch, last = null, replaced = false;
const send = m => { if (ch && ch.readyState === 'open') ch.send(JSON.stringify(m)); };
let again = 0;
function retry(why) {   // the streamer or the hosted system restarted, or the first try came too early: connect again
  if (replaced) return;
  s.textContent = why + ', connecting again';
  clearTimeout(again); again = setTimeout(() => start().catch(e => retry('failed: ' + e.message)), 2000);
}
async function start() {
  replaced = false;
  clearTimeout(again);
  if (pc) { pc.onconnectionstatechange = null; pc.close(); }
  ch = null; last = null;
  const offer = await (await fetch('session', { method: 'POST' })).json();
  if (!offer.sdp) throw new Error(offer.error || 'no offer');
  const cfg = offer.iceServers ? { iceServers: offer.iceServers, iceTransportPolicy: offer.iceTransportPolicy || 'all' } : undefined;
  pc = new RTCPeerConnection(cfg);
  pc.ontrack = e => {
    v.srcObject = e.streams[0] || new MediaStream([e.track]);
    for (const r of pc.getReceivers()) { if ('jitterBufferTarget' in r) r.jitterBufferTarget = 0; if ('playoutDelayHint' in r) r.playoutDelayHint = 0; }
  };
  pc.ondatachannel = e => {
    ch = e.channel;
    ch.onmessage = ev => {
      try {
        if (JSON.parse(ev.data).t === 'replaced') {
          replaced = true;
          clearTimeout(again);
          s.textContent = 'taken over by another tab — click to reconnect';
        }
      } catch {}
    };
  };
  pc.onconnectionstatechange = () => { if (replaced) return; s.textContent = pc.connectionState; if (['failed', 'disconnected', 'closed'].includes(pc.connectionState)) retry(pc.connectionState); };
  await pc.setRemoteDescription({ type: 'offer', sdp: offer.sdp });
  await pc.setLocalDescription(await pc.createAnswer());
  await new Promise(done => {
    if (pc.iceGatheringState === 'complete') return done();
    let t = setTimeout(done, 3000), fast = 0;
    const finish = () => { clearTimeout(t); clearTimeout(fast); done(); };
    pc.onicegatheringstatechange = () => pc.iceGatheringState === 'complete' && finish();
    pc.onicecandidate = e => { if (!e.candidate) finish(); else if (!fast && /typ (srflx|relay)/.test(e.candidate.candidate)) fast = setTimeout(finish, 150); };
  });
  await fetch('answer', { method: 'POST', body: pc.localDescription.sdp });
}
function at(e) {   // the pointer's place on the screen, 0..1 each way, inside the picture as the page scales it
  const r = v.getBoundingClientRect(), a = (v.videoWidth || 16) / (v.videoHeight || 10);
  let w = r.width, h = r.height;
  if (w / h > a) w = h * a; else h = w / a;
  return { x: (e.clientX - r.left - (r.width - w) / 2) / w, y: (e.clientY - r.top - (r.height - h) / 2) / h };
}
v.addEventListener('pointermove', e => { for (const c of (e.getCoalescedEvents ? e.getCoalescedEvents().slice(-1) : [e])) send({ t: 'm', ...at(c) }); });
// The modifiers as the browser has them now, sent with every button, key and wheel message: a key-up that never reached
// this page (a system shortcut took the keyboard away with Command down) must not leave the key down on the other side.
const mods = e => (e.metaKey ? 1 : 0) | (e.ctrlKey ? 2 : 0) | (e.altKey ? 4 : 0) | (e.shiftKey ? 8 : 0);
v.addEventListener('pointerdown', e => { if (replaced) { start().catch(err => retry('failed: ' + err.message)); e.preventDefault(); return; } v.focus(); v.setPointerCapture(e.pointerId); send({ t: 'm', ...at(e) }); send({ t: 'b', b: e.button, d: 1, mods: mods(e) }); e.preventDefault(); });
v.addEventListener('pointerup', e => { send({ t: 'm', ...at(e) }); send({ t: 'b', b: e.button, d: 0, mods: mods(e) }); e.preventDefault(); });
v.addEventListener('contextmenu', e => e.preventDefault());
// Scrolling goes over by the pixel, as the browser reports it (two fingers on a trackpad, either way). With ?gestures=1
// in the address it also goes over as a gesture that begins and, a moment after its last event, ends: what a swipe on
// the other side waits for. That is off by default: a swipe on a notification was not dismissed with it, and before the
// end of a gesture was sure to arrive, one such swipe stopped all scrolling there until the hosted system restarted.
const gestures = new URLSearchParams(location.search).get('gestures') === '1';
let scrollEnd = 0;
v.addEventListener('wheel', e => {
  const unit = e.deltaMode === 1 ? 40 : e.deltaMode === 2 ? 400 : 1;
  send({ t: 's', x: e.deltaX * unit, y: e.deltaY * unit, g: gestures ? 1 : 0, mods: mods(e) });
  if (gestures) { clearTimeout(scrollEnd); scrollEnd = setTimeout(() => send({ t: 'se' }), 150); }
  e.preventDefault();
}, { passive: false });
v.addEventListener('keydown', e => { send({ t: 'k', c: e.code, d: 1, mods: mods(e) }); e.preventDefault(); });
v.addEventListener('keyup', e => { send({ t: 'k', c: e.code, d: 0, mods: mods(e) }); e.preventDefault(); });
const release = () => send({ t: 'release' });
window.addEventListener('blur', release); v.addEventListener('blur', release); window.addEventListener('pagehide', release);
document.addEventListener('visibilitychange', () => { if (document.hidden) release(); });
window.xnuStats = async () => {   // for a check without a person: what arrives and how long it waits before it is shown
  const o = { state: pc && pc.connectionState, width: v.videoWidth, height: v.videoHeight, channel: ch && ch.readyState };
  for (const r of (await pc.getStats()).values()) {
    if (r.type === 'inbound-rtp' && r.kind === 'video') Object.assign(o, { frames: r.framesDecoded, fps: r.framesPerSecond, dropped: r.framesDropped, bytes: r.bytesReceived, jitterBufferMs: r.jitterBufferEmittedCount ? 1000 * r.jitterBufferDelay / r.jitterBufferEmittedCount : null, decoder: r.decoderImplementation });
    if (r.type === 'candidate-pair' && r.nominated) Object.assign(o, { rttMs: 1000 * r.currentRoundTripTime });
    if (r.type === 'remote-candidate') o.remote = r.protocol + ' ' + r.address + ':' + r.port;
  }
  return o;
};
setInterval(async () => { if (!pc || pc.connectionState !== 'connected') return; const o = await xnuStats(); if (last) s.textContent = (o.frames - last.frames) + ' frames a second, ' + Math.round((o.bytes - last.bytes) * 8 / 1000) + ' kbit/s, wait ' + Math.round(o.jitterBufferMs || 0) + ' ms'; last = o; }, 1000);
window.xnuSend = send;
start().catch(e => retry('failed: ' + e.message));
</script>'''


def worker(a):
    """One viewer, in a process of its own (started by the server): offerer (default) or answerer (--answerer)."""
    Gst.init(None)
    remote_offer, extra_ice = None, None
    if a.answerer:
        init_line = sys.stdin.readline()
        try:
            init_msg = json.loads(init_line)
            remote_offer = init_msg.get('sdp')
            extra_ice = init_msg.get('iceServers')
        except (ValueError, AttributeError):
            remote_offer = None
        if not remote_offer:
            print(json.dumps({'error': 'missing offer sdp'}), flush=True)
            os._exit(1)
    session = Session(a, Input(a.input), remote_offer=remote_offer, extra_ice_servers=extra_ice)
    signal.signal(signal.SIGTERM, lambda *_: session.close())
    signal.signal(signal.SIGUSR1, lambda *_: session.close(replaced=True))

    def finish_handshake():
        sdp = session.local_offer()
        payload = {'sdp': sdp}
        if session.turn_ice:
            payload['iceServers'] = session.turn_ice
            payload['iceTransportPolicy'] = 'all'
        print(json.dumps(payload), flush=True)
        if sdp is None:
            os._exit(1)

    def stdin_loop():
        for line in sys.stdin:
            try:
                msg = json.loads(line)
                if 'sdp' in msg and not a.answerer:
                    session.answer(msg['sdp'])
                elif 'candidate' in msg:
                    GLib.idle_add(session.add_ice_candidate, msg['candidate'])
            except (ValueError, KeyError, TypeError):
                pass
        session.close()   # the server went away

    def report():
        while True:
            time.sleep(5)
            print(json.dumps({'frames': session.pushed, 'reads': session.reads, 'seconds': round(time.time() - session.started, 1)}), flush=True)

    threading.Thread(target=finish_handshake, daemon=True).start()
    threading.Thread(target=stdin_loop, daemon=True).start()
    threading.Thread(target=report, daemon=True).start()
    GLib.MainLoop().run()


def serve(a, argv):
    state = {'worker': None, 'stats': {}, 'lock': threading.Lock()}

    def stop(replaced=False):
        w = state['worker']
        if w and w.poll() is None:
            if replaced:
                w.send_signal(signal.SIGUSR1)
            else:
                w.terminate()
            try:
                w.wait(3)
            except subprocess.TimeoutExpired:
                w.kill(); w.wait()
        state['worker'] = None

    def follow(w):   # the worker's reports, until it ends
        for line in w.stdout:
            try:
                state['stats'] = json.loads(line)
            except ValueError:
                pass

    class Handler(BaseHTTPRequestHandler):
        def reply(self, code, kind, body):
            self.send_response(code); self.send_header('Content-Type', kind)
            self.send_header('Content-Length', str(len(body))); self.send_header('Cache-Control', 'no-store')
            self.end_headers(); self.wfile.write(body)

        def do_GET(self):
            if self.path.split('?')[0] == '/':
                self.reply(200, 'text/html; charset=utf-8', PAGE.encode())
            elif self.path == '/stats':
                w = state['worker']
                self.reply(200, 'application/json', json.dumps({'viewer': bool(w and w.poll() is None), **state['stats']}).encode())
            else:
                self.reply(404, 'text/plain', b'not found')

        def do_POST(self):
            body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
            if self.path == '/session':       # one viewer: a new one replaces the old
                with state['lock']:
                    stop(replaced=True)
                    w = subprocess.Popen([sys.executable, os.path.abspath(__file__), '--worker'] + argv, stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE, text=True, bufsize=1)
                    state['worker'], state['stats'] = w, {}
                    line = w.stdout.readline() if select.select([w.stdout], [], [], 25)[0] else ''
                    try:
                        offer_msg = json.loads(line)
                        sdp = offer_msg.get('sdp')
                    except (ValueError, KeyError, AttributeError):
                        offer_msg, sdp = {}, None
                    if not sdp:
                        stop(); self.reply(500, 'application/json', b'{"error": "no offer"}'); return
                    threading.Thread(target=follow, args=(w,), daemon=True).start()
                self.reply(200, 'application/json', json.dumps(offer_msg).encode())
            elif self.path == '/offer':        # answerer mode for relay clients (radius-vm-agent)
                try:
                    req_msg = json.loads(body.decode('utf8', 'replace'))
                    offer_sdp = req_msg.get('sdp') if isinstance(req_msg, dict) else None
                    ice_servers = req_msg.get('iceServers') if isinstance(req_msg, dict) else None
                except ValueError:
                    offer_sdp, ice_servers = None, None
                if not isinstance(offer_sdp, str) or not offer_sdp:
                    self.reply(400, 'application/json', b'{"error": "missing sdp"}'); return
                with state['lock']:
                    stop(replaced=True)
                    w = subprocess.Popen(
                        [sys.executable, os.path.abspath(__file__), '--worker', '--answerer'] + argv,
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
                    state['worker'], state['stats'] = w, {}
                    try:
                        w.stdin.write(json.dumps({'sdp': offer_sdp, 'iceServers': ice_servers}) + '\n')
                        w.stdin.flush()
                    except OSError:
                        stop(); self.reply(500, 'application/json', b'{"error": "worker write failed"}'); return
                    line = w.stdout.readline() if select.select([w.stdout], [], [], 25)[0] else ''
                    try:
                        ans_msg = json.loads(line)
                        sdp = ans_msg.get('sdp')
                    except (ValueError, KeyError, AttributeError):
                        ans_msg, sdp = {}, None
                    if not sdp:
                        stop(); self.reply(500, 'application/json', b'{"error": "no answer"}'); return
                    threading.Thread(target=follow, args=(w,), daemon=True).start()
                self.reply(200, 'application/json', json.dumps(ans_msg).encode())
            elif self.path == '/ice' and state['worker'] and state['worker'].poll() is None:
                try:
                    ice_msg = json.loads(body.decode('utf8', 'replace'))
                    cand = ice_msg.get('candidate') if isinstance(ice_msg, dict) else None
                    if isinstance(cand, dict):
                        state['worker'].stdin.write(json.dumps({'candidate': cand}) + '\n')
                        state['worker'].stdin.flush()
                    self.reply(200, 'application/json', b'{"ok": true}')
                except (ValueError, OSError):
                    self.reply(400, 'application/json', b'{"error": "invalid ice"}')
            elif self.path == '/answer' and state['worker'] and state['worker'].poll() is None:
                try:
                    state['worker'].stdin.write(json.dumps({'sdp': body.decode('utf8', 'replace')}) + '\n')
                    state['worker'].stdin.flush()
                    self.reply(200, 'text/plain', b'ok')
                except OSError:
                    self.reply(500, 'text/plain', b'the viewer process ended')
            else:
                self.reply(404, 'text/plain', b'not found')

        def log_message(self, *args):
            pass

    host, port = a.http.rsplit(':', 1)
    server = ThreadingHTTPServer((host, int(port)), Handler)
    signal.signal(signal.SIGTERM, lambda *_: (stop(), os._exit(0)))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    stop()


def main():
    _load_gst()
    p = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    p.add_argument('--fb', default='auto',
                   help='framebuffer device or dump file (default: /dev/xnu-fb when readable, else /dev/shm/xnu-fb.raw)')
    p.add_argument('--screen', default='1280x800')
    p.add_argument('--input', default='/var/tmp/xnu-input'); p.add_argument('--fps', type=int, default=60)
    p.add_argument('--http', default='127.0.0.1:8555'); p.add_argument('--media-port', type=int, default=8556)
    p.add_argument('--advertise', default='127.0.0.1'); p.add_argument('--host-ip', default='')
    p.add_argument('--turn-server', default=''); p.add_argument('--turn-local', default='')
    p.add_argument('--turn-secret-file', default='')
    p.add_argument('--codec', choices=('h264', 'vp8'), default='h264'); p.add_argument('--kbps', type=int, default=8000)
    p.add_argument('--worker', action='store_true', help=argparse.SUPPRESS)
    p.add_argument('--answerer', action='store_true', help=argparse.SUPPRESS)
    a = p.parse_args()
    if a.turn_server and not a.turn_secret_file:
        sys.exit('--turn-server requires --turn-secret-file')
    a.fb = resolve_fb_path(a.fb)
    a.width, a.height = (int(v) for v in a.screen.split('x'))
    try:
        is_chr, a.width, a.height, _fb_size = probe_fb(a.fb, a.width, a.height)
    except (OSError, ValueError) as exc:
        sys.exit(str(exc))
    if not a.host_ip and not a.turn_server:   # the address of the interface the default route leaves by
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.connect(('192.0.2.1', 9)); a.host_ip = s.getsockname()[0]; s.close()
    if a.worker:
        worker(a)
        return
    fb_label = '%s (%dx%d zero-copy)' % (a.fb, a.width, a.height) if is_chr else '%s (%dx%d)' % (a.fb, a.width, a.height)
    if a.turn_server:
        print('page http://%s/  fb %s  media relay via %s (vm via %s)  %s %d kbit/s' % (a.http, fb_label, a.turn_server, a.turn_local or a.turn_server, a.codec, a.kbps), flush=True)
    else:
        print('page http://%s/  fb %s  media %s:%d-%d (offered as %s)  %s %d kbit/s' % (a.http, fb_label, a.host_ip, a.media_port, a.media_port + MEDIA_PORTS - 1, a.advertise, a.codec, a.kbps), flush=True)
    serve(a, [x for x in sys.argv[1:] if x != '--worker'])


if __name__ == '__main__':
    main()
