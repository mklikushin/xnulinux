#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/cloud/vm
export XNU_REPO=$T/repo
cd "$T" || exit 1
mkdir image
touch image/{mac.img,mac.conf,trustcache.bin}
stub lsmod <<'EOF'
if [ -e loaded ]; then echo 'xnu 123 0'; fi
EOF
for tool in sudo cp sleep sync; do stub "$tool" </dev/null; done
touch loaded
boot=$XNU_REPO/tools/cloud/vm/boot-image.sh
check "reject running module" not bash "$boot" image
check "no sidecar changes" not called 'cp '
rm loaded
echo 'exit 1' >"$XNU_REPO/scripts/xnulinux-boot.sh"
check "reject failed boot" not bash "$boot" image
check "absolute paths" called "cp $T/image/mac.conf"
check "no wait" not called '^sleep '
finish
