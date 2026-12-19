#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Tests for tools/krunkit/{run-vm.sh,prepare-golden-ubuntu.sh} using stand-in commands (lib.sh).
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/krunkit gpu/venus/virglrenderer-patches
P=$T/repo
export T

# ---- run-vm.sh: start, status, stop with stand-in krunkit, gvproxy, curl
mkdir -p "$T/bin-krun" "$T/vm"
: >"$T/vm/disk.raw"
: >"$T/vm/seed.iso"

cat >"$T/krunkit.py" <<'PY'
import os, signal, sys, time
T = os.environ['T']
open(f'{T}/krunkit.args', 'w').write(' '.join(sys.argv[1:]) + '\n')
def term(*_): os._exit(0)
signal.signal(signal.SIGTERM, term)
while True:
    time.sleep(0.05)
PY

stub krunkit "$T/bin-krun" <<'EOF'
exec python3 "$T/krunkit.py" "$@"
EOF

stub gvproxy "$T/bin-krun" <<'EOF'
s=""; api=""; pf=""
while [ $# -gt 0 ]; do
  case "$1" in
    -listen-vfkit) s=${2#unixgram://}; shift 2;;
    -listen) api=${2#unix://}; shift 2;;
    -pid-file) pf=$2; shift 2;;
    *) shift;;
  esac
done
echo $$ > "$pf"
exec python3 - "$s" "$api" <<'PY'
import os, signal, socket, sys, time
for p, t in [(sys.argv[1], socket.SOCK_DGRAM), (sys.argv[2], socket.SOCK_STREAM)]:
    sock = socket.socket(socket.AF_UNIX, t)
    sock.bind(p)
def term(*_): os._exit(0)
signal.signal(signal.SIGTERM, term)
while True:
    time.sleep(0.05)
PY
EOF

stub curl <<'EOF'
case "$*" in
  */services/dhcp/leases*) echo '{"192.168.127.2":"52:54:00:aa:bb:cc"}';;
  */services/forwarder/expose*)
    [ ! -e "$T/expose-fail" ] || { echo 'bind: address already in use'; exit 22; }
    echo '{}'
    ;;
esac
EOF

STATE="$T/state1"
/bin/bash "$P/tools/krunkit/run-vm.sh" start \
  --state "$STATE" \
  --disk "$T/vm/disk.raw" \
  --seed-iso "$T/vm/seed.iso" \
  --krunkit "$T/bin-krun/krunkit" \
  --gvproxy "$T/bin-krun/gvproxy" \
  --cpus 4 --memory 14336 --ssh-port 2244 --mac 52:54:00:aa:bb:cc >"$T/out" 2>&1
s=$?
check 'run-vm.sh start succeeds and reports forwarded ssh port' eval '[ $s = 0 ] && grep -q "ssh=127.0.0.1:2244" "$T/out"'
check '... status reports running' /bin/bash "$P/tools/krunkit/run-vm.sh" status --state "$STATE"
check '... krunkit received virtio-gpu and seed ISO devices' eval 'grep -q "virtio-gpu,width=1280,height=800" "$T/krunkit.args" && grep -q "seed.iso" "$T/krunkit.args"'
/bin/bash "$P/tools/krunkit/run-vm.sh" stop --state "$STATE" >"$T/out" 2>&1
s=$?
check '... stop terminates VM cleanly and status reports stopped' eval '[ $s = 0 ] && ! /bin/bash "$P/tools/krunkit/run-vm.sh" status --state "$STATE" >/dev/null 2>&1'

# Fail cleanly when port expose fails (no leaked krunkit/gvproxy)
: >"$T/expose-fail"
/bin/bash "$P/tools/krunkit/run-vm.sh" start \
  --state "$STATE" \
  --disk "$T/vm/disk.raw" \
  --krunkit "$T/bin-krun/krunkit" \
  --gvproxy "$T/bin-krun/gvproxy" \
  --ssh-port 2244 --mac 52:54:00:aa:bb:cc >"$T/out" 2>&1
s=$?
rm -f "$T/expose-fail"
check 'run-vm.sh cleans up processes when gvproxy port forward fails' eval '[ $s != 0 ] && ! /bin/bash "$P/tools/krunkit/run-vm.sh" status --state "$STATE" >/dev/null 2>&1'

# ---- prepare-golden-ubuntu.sh: minimal valid QCOW2 v3 -> sparse raw + wildcard DHCP seed
python3 - "$T/tiny.qcow2" <<'PY'
import struct, sys
cluster_bits = 16  # 64 KiB
cluster_sz = 1 << cluster_bits
vsize = cluster_sz * 2
l1_off = cluster_sz
l2_off = cluster_sz * 2
data_off = cluster_sz * 3
hdr = struct.pack(">4sIQIIQIIQQI", b"QFI\xfb", 3, 0, 0, cluster_bits, vsize, 0, 1, l1_off, 0, 0)
buf = bytearray(cluster_sz * 4)
buf[:len(hdr)] = hdr
struct.pack_into(">Q", buf, l1_off, l2_off | (1 << 63))
struct.pack_into(">Q", buf, l2_off, data_off | (1 << 63))
buf[data_off:data_off + 11] = b"HELLO_QCOW2"
open(sys.argv[1], "wb").write(buf)
PY

echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey test@example.com" >"$T/id.pub"
stub hdiutil <<'EOF'
out=""; src=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2;;
    *) src=$1; shift;;
  esac
done
cp "$src/user-data" "$T/captured-user-data"
: >"$out"
EOF

/bin/bash "$P/tools/krunkit/prepare-golden-ubuntu.sh" \
  --out "$T/prep" \
  --ssh-pubkey "$T/id.pub" \
  --cloudimg "$T/tiny.qcow2" \
  --size-gib 1 >"$T/out" 2>&1
s=$?
check 'prepare-golden-ubuntu.sh converts QCOW2 and creates seed.iso' eval '[ $s = 0 ] && [ -f "$T/prep/base-ubuntu.raw" ] && [ -f "$T/prep/seed.iso" ]'
check '... raw image preserves QCOW2 payload bytes' python3 -c "assert open('$T/prep/base-ubuntu.raw', 'rb').read(11) == b'HELLO_QCOW2'"
check '... user-data configures wildcard netplan DHCP and disables cloud-init network pinning' \
  eval 'grep -q "99-disable-network-config.cfg" "$T/captured-user-data" && grep -q "name: \"e\*\"" "$T/captured-user-data"'

finish
