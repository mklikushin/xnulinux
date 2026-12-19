#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Tests for kernel/kext CI cache key isolation (scripts/ci/kernel-cache-key.py)
# and the local HTTP-to-GCS ccache proxy (scripts/ci/ccache-gcs-proxy.py).
. "$(dirname "$0")/lib.sh"
sandbox_repo xnu-patches kexts
P=$T/repo
KK="$P/scripts/ci/kernel-cache-key.py"
PROXY="$P/scripts/ci/ccache-gcs-proxy.py"

keys_to() {
  local out=$1; shift
  python3 "$KK" --repo "$P" --arch aarch64 --os-id ubuntu-24.04 --clang-version llvm-21 \
    --dvm-rev deadbeef1234 --home-dir /home/runner "$@" > "$out"
}

changed_keys() {
  python3 - "$1" "$2" <<'PY'
import sys
def load(p):
    return dict(line.strip().split("=", 1) for line in open(p) if "=" in line)
a, b = load(sys.argv[1]), load(sys.argv[2])
print(" ".join(sorted(k for k in set(a) | set(b) if a.get(k) != b.get(k))))
PY
}

# 1. Baseline keys
keys_to "$T/base.env" --xnu-assertions 1 --amfi-platform 27
check "kernel-cache-key.py emits toolchain, ccache, kernel_input, and apple_kc_sha256" \
  eval 'grep -q "^toolchain_key=ktc-v1-" "$T/base.env" &&
        grep -q "^ccache_key=kcc-v1-" "$T/base.env" &&
        grep -q "^kernel_input_key=kkc-v1-" "$T/base.env" &&
        grep -q "^apple_kc_sha256=[0-9a-f]\{64\}$" "$T/base.env"'

# 2. Editing an XNU patch changes ONLY kernel_input_key (toolchain and ccache stay reusable)
echo "# touch" > "$P/xnu-patches/9999-test.patch"
keys_to "$T/after_patch.env" --xnu-assertions 1 --amfi-platform 27
check "xnu-patches edit changes only kernel_input_key" \
  [ "$(changed_keys "$T/base.env" "$T/after_patch.env")" = "kernel_input_key" ]

# 3. Editing a kext changes ONLY kernel_input_key
cp "$T/after_patch.env" "$T/prev.env"
echo "// touch" >> "$P/kexts/XnuCPU/XnuCPU.cpp"
keys_to "$T/after_kext.env" --xnu-assertions 1 --amfi-platform 27
check "kext edit changes only kernel_input_key" \
  [ "$(changed_keys "$T/prev.env" "$T/after_kext.env")" = "kernel_input_key" ]

# 4. Changing XNU_ASSERTIONS changes ccache_key and kernel_input_key, NOT toolchain_key
cp "$T/after_kext.env" "$T/prev.env"
keys_to "$T/after_assert.env" --xnu-assertions 0 --amfi-platform 27
check "XNU_ASSERTIONS=0 changes ccache_key and kernel_input_key only" \
  [ "$(changed_keys "$T/prev.env" "$T/after_assert.env")" = "ccache_key kernel_input_key" ]

# 5. Changing vm-xnu-build.sh invalidates toolchain_key, ccache_key, and kernel_input_key
cp "$T/after_assert.env" "$T/prev.env"
echo "# touch" >> "$P/scripts/vm-xnu-build.sh"
keys_to "$T/after_tc.env" --xnu-assertions 0 --amfi-platform 27
check "vm-xnu-build.sh edit invalidates toolchain_key, ccache_key, and kernel_input_key" \
  [ "$(changed_keys "$T/prev.env" "$T/after_tc.env")" = "ccache_key kernel_input_key toolchain_key" ]

# 6. End-to-end test of ccache-gcs-proxy.py against a local mock GCS HTTP server
python3 - "$PROXY" "$T" <<'PY'
import http.client, http.server, json, os, subprocess, sys, threading, time
from pathlib import Path

proxy_script = sys.argv[1]
tmpdir = Path(sys.argv[2])
store = {}
seen_auth = []

class MockGCS(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass
    def do_GET(self):
        seen_auth.append(self.headers.get("Authorization"))
        if self.path in store:
            body = store[self.path]
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
    def do_PUT(self):
        seen_auth.append(self.headers.get("Authorization"))
        n = int(self.headers.get("Content-Length", "0"))
        store[self.path] = self.rfile.read(n)
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

mock = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockGCS)
mock_port = mock.server_address[1]
threading.Thread(target=mock.serve_forever, daemon=True).start()

tok = tmpdir / "tok"
tok.write_text("secret-test-token\n")
pfile = tmpdir / "port"

def start_proxy(extra):
    if pfile.exists():
        pfile.unlink()
    proc = subprocess.Popen(
        [sys.executable, proxy_script, "--bucket", "bkt", "--prefix", "ccache/v1/k",
         "--endpoint", f"http://127.0.0.1:{mock_port}", "--token-file", str(tok),
         "--port", "0", "--port-file", str(pfile), *extra],
        stderr=subprocess.PIPE, text=True,
    )
    for _ in range(100):
        if pfile.exists():
            return proc, int(pfile.read_text().strip())
        time.sleep(0.02)
    raise AssertionError("proxy did not bind")

def req(port, method, path, body=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    c.request(method, path, body=body, headers={"Content-Length": str(len(body))} if body is not None else {})
    r = c.getresponse()
    data = r.read()
    c.close()
    return r.status, data

# Read-write mode
proc, port = start_proxy([])
try:
    assert req(port, "GET", "/a/b/obj")[0] == 404
    assert req(port, "PUT", "/a/b/obj", b"hello-obj")[0] == 200
    st, data = req(port, "GET", "/a/b/obj")
    assert st == 200 and data == b"hello-obj", (st, data)
    assert "/bkt/ccache/v1/k/a/b/obj" in store
    assert all(a == "Bearer secret-test-token" for a in seen_auth), seen_auth
    assert req(port, "GET", "/../escape")[0] == 400
    st, raw = req(port, "GET", "/_stats")
    stats = json.loads(raw)
    assert st == 200 and stats == {"errors": 0, "hits": 1, "misses": 1, "puts": 1}, stats
finally:
    proc.terminate(); proc.wait(timeout=5)

# Read-only mode
proc, port = start_proxy(["--read-only"])
try:
    assert req(port, "GET", "/a/b/obj") == (200, b"hello-obj")
    assert req(port, "PUT", "/a/b/other", b"nope")[0] == 403
    assert "/bkt/ccache/v1/k/a/b/other" not in store
finally:
    proc.terminate(); proc.wait(timeout=5)

mock.shutdown()
PY
check "ccache-gcs-proxy forwards GET/PUT with Bearer auth, enforces read-only, blocks .., tracks stats" [ $? = 0 ]

finish
