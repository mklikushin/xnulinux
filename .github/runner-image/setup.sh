#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Startup script for building the xnu-runner image: toolchains the Linux jobs install, plus the Actions runner.
set -euxo pipefail
exec > >(tee /var/log/xnu-runner-setup.log) 2>&1
arch=$(dpkg --print-architecture); [ "$arch" = amd64 ] && rarch=x64 || rarch=arm64
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends autoconf automake build-essential clang lld llvm gdisk git hfsprogs \
  libdrm-dev libssl-dev libtool libvulkan-dev mesa-vulkan-drivers pkg-config python3 python3-packaging python3-yaml \
  python3-pip python3-venv uuid-runtime jq curl ca-certificates zstd xz-utils unzip zip cpio rsync bison flex bc \
  libelf-dev dwarves cmake ninja-build meson kmod sudo file patch "linux-headers-$(uname -r)" linux-headers-generic \
  libncurses-dev gawk
apt-get install -y lzfse || true
apt-get install -y "linux-modules-extra-$(uname -r)" || true
# GitHub CLI from the distribution
apt-get install -y gh || true
useradd -m -s /bin/bash runner
echo 'runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/runner; chmod 440 /etc/sudoers.d/runner
mkdir -p /opt/actions-runner; cd /opt/actions-runner
name=actions-runner-linux-$rarch-2.339.1.tar.gz
curl -fsSLo "$name" "https://github.com/actions/runner/releases/download/v2.339.1/$name"
want=$(grep "^$name " /dev/stdin <<'DIG' | cut -d' ' -f2
actions-runner-linux-arm64-2.339.1.tar.gz e281e58381a03c67a5f4387b0323ac57c879e24872a46e14570b1ef0690f49d0
actions-runner-linux-x64-2.339.1.tar.gz 54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f
DIG
)
echo "$want  $name" | sha256sum -c -
tar -xzf "$name"; rm "$name"
./bin/installdependencies.sh
chown -R runner:runner /opt/actions-runner
mkdir -p /home/runner/work && chown runner:runner /home/runner/work
apt-get clean
# the per-VM script (runner-boot.sh) arrives as each VM's startup-script; nothing else runs at boot
sync
echo XNU-RUNNER-IMAGE-READY
poweroff
