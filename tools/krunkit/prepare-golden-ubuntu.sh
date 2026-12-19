#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On an Apple Silicon Mac (no sudo, no qemu-img):
# Prepare a sparse raw Ubuntu 24.04 arm64 disk image and a cloud-init seed ISO configured with
# wildcard netplan DHCP (`match: { name: "e*" }`) and disabled cloud-init network regeneration.
# Without the wildcard netplan config, Ubuntu's 50-cloud-init.yaml pins the first VM's MAC address
# and APFS clones (`cp -c`) with unique MACs never obtain a gvproxy DHCP lease.
#
# Usage:
#   tools/krunkit/prepare-golden-ubuntu.sh --out DIR --ssh-pubkey FILE [options]
#
# Options:
#   --out DIR          output directory (writes base-ubuntu.raw and seed.iso) [required]
#   --ssh-pubkey FILE  SSH public key to authorize for the ubuntu user [required]
#   --cloudimg FILE    existing noble-server-cloudimg-arm64.img [default: downloaded into OUT]
#   --size-gib N       virtual disk size in GiB [default: 96]
#   --user NAME        Linux user name [default: ubuntu]
#   --hostname NAME    guest hostname [default: xnulinux-vm]
set -euo pipefail

show_help() { sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'; }

OUT=""
SSH_PUBKEY=""
CLOUDIMG=""
SIZE_GIB=96
GUEST_USER="ubuntu"
HOSTNAME="xnulinux-vm"
CLOUDIMG_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img"

while [ $# -gt 0 ]; do
  case "$1" in
    --out)
      OUT="${2:?--out needs a directory}"
      shift 2
      ;;
    --ssh-pubkey)
      SSH_PUBKEY="${2:?--ssh-pubkey needs a file}"
      shift 2
      ;;
    --cloudimg)
      CLOUDIMG="${2:?--cloudimg needs a file}"
      shift 2
      ;;
    --size-gib)
      SIZE_GIB="${2:?--size-gib needs a number}"
      shift 2
      ;;
    --user)
      GUEST_USER="${2:?--user needs a name}"
      shift 2
      ;;
    --hostname)
      HOSTNAME="${2:?--hostname needs a name}"
      shift 2
      ;;
    -h | --help)
      show_help
      exit 0
      ;;
    *)
      echo "prepare-golden-ubuntu.sh: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

[ -n "$OUT" ] || {
  echo "prepare-golden-ubuntu.sh: --out DIR is required" >&2
  exit 2
}
[ -n "$SSH_PUBKEY" ] && [ -r "$SSH_PUBKEY" ] || {
  echo "prepare-golden-ubuntu.sh: --ssh-pubkey FILE is required and must be readable" >&2
  exit 2
}
case "$SIZE_GIB" in
  '' | *[!0-9]*)
    echo "prepare-golden-ubuntu.sh: --size-gib must be a whole number" >&2
    exit 2
    ;;
esac

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

if [ -z "$CLOUDIMG" ]; then
  CLOUDIMG="$OUT/noble-server-cloudimg-arm64.img"
  if [ ! -f "$CLOUDIMG" ]; then
    curl -fsSLo "$CLOUDIMG.part" "$CLOUDIMG_URL"
    mv "$CLOUDIMG.part" "$CLOUDIMG"
  fi
else
  [ -r "$CLOUDIMG" ] || {
    echo "prepare-golden-ubuntu.sh: cloud image not readable: $CLOUDIMG" >&2
    exit 1
  }
fi

PUBKEY="$(head -n 1 "$SSH_PUBKEY")"
[ -n "$PUBKEY" ] || {
  echo "prepare-golden-ubuntu.sh: empty SSH public key: $SSH_PUBKEY" >&2
  exit 1
}

SEED_DIR="$(mktemp -d "${OUT}/seed.XXXXXX")"
trap 'rm -rf "$SEED_DIR"' EXIT

cat >"$SEED_DIR/meta-data" <<EOF
instance-id: ${HOSTNAME}-01
local-hostname: ${HOSTNAME}
EOF

cat >"$SEED_DIR/user-data" <<EOF
#cloud-config
users:
  - name: ${GUEST_USER}
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: users, admin, render, video
    shell: /bin/bash
    ssh_authorized_keys:
      - ${PUBKEY}
write_files:
  - path: /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    content: |
      network: {config: disabled}
  - path: /etc/netplan/60-wildcard-dhcp.yaml
    permissions: "0600"
    content: |
      network:
        version: 2
        ethernets:
          all-en:
            match:
              name: "e*"
            dhcp4: true
runcmd:
  - rm -f /etc/netplan/50-cloud-init.yaml
  - netplan apply
EOF

rm -f "$OUT/seed.iso"
hdiutil makehybrid -o "$OUT/seed.iso" -iso -joliet -default-volume-name cidata "$SEED_DIR" >/dev/null

python3 - "$CLOUDIMG" "$OUT/base-ubuntu.raw" "$SIZE_GIB" <<'PY'
import os
import struct
import sys
import zlib

src, dst, size_gib = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(src, "rb") as f:
    hdr = f.read(72)
    (
        magic,
        version,
        backing_off,
        _backing_sz,
        cluster_bits,
        vsize,
        crypt,
        l1_sz,
        l1_off,
        _ref_off,
        _ref_clusters,
    ) = struct.unpack(">4sIQIIQIIQQI", hdr[:60])
    if magic != b"QFI\xfb" or version not in (2, 3):
        sys.exit(f"prepare-golden-ubuntu: unsupported QCOW2 image: {src}")
    if backing_off != 0 or crypt != 0:
        sys.exit(f"prepare-golden-ubuntu: backing files and encryption are unsupported: {src}")
    cluster_sz = 1 << cluster_bits
    l2_entries = cluster_sz // 8
    f.seek(l1_off)
    l1 = struct.unpack(f">{l1_sz}Q", f.read(l1_sz * 8))
    cshift = 62 - (cluster_bits - 8)
    cmask = (1 << cshift) - 1

    part = dst + ".part"
    with open(part, "wb") as out:
        out.truncate(max(vsize, size_gib << 30))
        for i, l1e in enumerate(l1):
            l2_off = l1e & 0x00FFFFFFFFFFFE00
            if not l2_off:
                continue
            f.seek(l2_off)
            l2 = struct.unpack(f">{l2_entries}Q", f.read(cluster_sz))
            for j, l2e in enumerate(l2):
                if l2e == 0:
                    continue
                guest_off = (i * l2_entries + j) * cluster_sz
                if l2e & (1 << 62):
                    comp_off = l2e & cmask
                    nb_sectors = ((l2e >> cshift) & ((1 << (62 - cshift)) - 1)) + 1
                    f.seek(comp_off)
                    raw = f.read(nb_sectors * 512)
                    data = zlib.decompress(raw, -15)[:cluster_sz]
                    if any(data):
                        out.seek(guest_off)
                        out.write(data)
                else:
                    if l2e & 1:
                        continue
                    host_off = l2e & 0x00FFFFFFFFFFFE00
                    if not host_off:
                        continue
                    f.seek(host_off)
                    data = f.read(cluster_sz)
                    if any(data):
                        out.seek(guest_off)
                        out.write(data)
os.replace(part, dst)
PY

echo "prepare-golden-ubuntu.sh: wrote $OUT/base-ubuntu.raw (${SIZE_GIB} GiB sparse) and $OUT/seed.iso"
