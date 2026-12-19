#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# shellcheck source=tests/scripts/lib.sh
. "$(dirname "$0")/lib.sh"
[ "$(uname)" = Linux ] || exit 0
sandbox_repo tools/cloud/vm gpu/xnu-cpu-metal
cd "$T" || exit 1
mkdir -p sdk/System/Library/Frameworks/Metal.framework
touch sdk/System/Library/Frameworks/Metal.framework/Metal.tbd
for tool in clang-21 clang ld64.lld llvm-ar llvm-objcopy llvm-install-name-tool python3 cmake ninja meson glslangValidator curl; do stub "$tool" </dev/null; done
stub llvm-lipo <<'STUB'
if [ "$1" = -archs ]; then echo 'arm64 arm64e'; fi
STUB
stub clang++ <<'STUB'
for arg in "$@"; do
  case "$arg" in */XnuCpuMetalPlugin.mm) cat "$arg" >>"$T/compiled" || exit 1 ;; esac
done
STUB
build() {
  bash repo/tools/cloud/vm/build-gpu-bundle-linux.sh --sdk "$T/sdk" --work "$T/work" --out "$T/out" "$@"
}
check "initialize work" build preflight
for f in xnu-cpu-metal/src/xnu-m2v-bridge/target/aarch64-apple-darwin/release/libxnu_m2v.dylib out/m2v-arm64e/libxnu_m2v.dylib out/vkl-{arm64,arm64e}-install/lib/libvulkan.1.dylib out/lavapipe-{arm64,arm64e}/lib/libvulkan_lvp.dylib; do
  mkdir -p "work/$(dirname "$f")"
  echo lib >"work/$f"
done
for revision in one two; do
  echo "$revision" >repo/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm
  check "bundle $revision" build bundle
  check "compiled both slices of $revision" test "$(grep -cx "$revision" compiled)" = 2
done
echo change >>repo/gpu/xnu-cpu-metal/src/xnu-m2v-bridge/src/lib.rs
check "reject changed bridge" not build bundle
finish
