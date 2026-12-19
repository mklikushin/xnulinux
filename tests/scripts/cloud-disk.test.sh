#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# shellcheck source=tests/scripts/lib.sh
. "$(dirname "$0")/lib.sh"
[ "$(uname)" = Linux ] || exit 0
sandbox_repo tools/cloud/vm tools/hosted/gui-user.py
cd "$T" || exit 1
# shellcheck disable=SC1091
. repo/tools/cloud/vm/build-disk-linux.lock
dvm=work/macOS-DroidVM
mkdir -p "$dvm/configs"
cp "repo/tools/cloud/vm/macos-$MACOS_PROFILE.json" "$dvm/configs/"
art=$dvm/artifacts/xnulinux-$MACOS_PROFILE
mkdir -p "$dvm"/{sources/apfsprogs/mkapfs,toolchains/ipsw,sources/linux-apfs-rw} "$art"/{app-cryptex,dec} out bundle/Contents/{MacOS,Frameworks}
touch "$dvm"/sources/linux-apfs-rw/apfs.ko bundle/Contents/{MacOS/XnuCpuMetal,Frameworks/libvulkan_lvp.dylib,Info.plist}
touch "$dvm"/{sources/apfsprogs/mkapfs/mkapfs,toolchains/ipsw/ipsw}
chmod +x "$dvm"/{sources/apfsprogs/mkapfs/mkapfs,toolchains/ipsw/ipsw}
for f in "$art"/{os.raw,item,app-cryptex/item,dec/item} out/{mac.img,trustcache.bin} fixture; do echo x >"$f"; done
chmod 600 fixture
printf '%s\titem\n' StaticTrustCache Cryptex1,{SystemTrustCache,AppTrustCache,AppOS,SystemOS} >"$art/members.tsv"
printf 'ROOT_UUID=%036d\nBOOT_UUID=%036d\nMACOS=test\n' 0 0 >out/mac.conf
stub git <<<"echo $DROIDVM_COMMIT"
stub modinfo <<'STUB'
echo "vermagic: $(uname -r) test"
STUB
stub sudo <<'STUB'
shift
[ "$1" != cat ] && exec "$@"
exit 1
STUB
stub python3 </dev/null
stub lsmod </dev/null
build() {
  bash repo/tools/cloud/vm/build-disk-linux.sh --work "$T/work" --out "$T/out" --gpu-bundle "$T/bundle" --password-file "$T/fixture" "$@" >log
}
check "initial stage and finish" build stage finish
check "initial ready" grep -q 'disk ready' log
check "force restage" build --force stage stage
check "did not reuse old sidecars" not grep -q 'disk ready' log
check "finish restaged image" build finish
check "ready again" grep -q 'disk ready' log
finish
