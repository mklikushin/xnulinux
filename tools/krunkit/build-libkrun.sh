#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On an Apple Silicon Mac (no sudo, without touching Homebrew's libkrun):
# Build slp/virglrenderer with gpu/venus/virglrenderer-patches/0001-vkr-tombstone-failed-pipelines.patch
# and tools/krunkit/patches/*.patch (wait-ring-seqno deadlock fix), then build containers/libkrun
# statically linked against it into $PREFIX, plus a relinked $PREFIX/bin/krunkit binary pointing at
# $PREFIX/lib/libkrun.1.dylib (leaving Homebrew's global install untouched).
#
# Usage:
#   tools/krunkit/build-libkrun.sh [--prefix DIR] [--work DIR] [--homebrew-prefix DIR]
#
# Environment defaults:
#   PREFIX            $HOME/.local/krunkit-patched
#   W                 $HOME/w/krunkit-libkrun
#   HOMEBREW_PREFIX   /opt/homebrew
#   JOBS              $(sysctl -n hw.ncpu) (capped to 4 when unset on shared hosts via JOBS=4)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
PATCH_TOMBSTONE="$REPO/gpu/venus/virglrenderer-patches/0001-vkr-tombstone-failed-pipelines.patch"

PREFIX="${PREFIX:-$HOME/.local/krunkit-patched}"
W="${W:-$HOME/w/krunkit-libkrun}"
HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-/opt/homebrew}"
JOBS="${JOBS:-4}"
EXTRA_PATCHES=()

VIRGL_TAG="0.10.4e-krunkit"
VIRGL_URL="https://gitlab.freedesktop.org/slp/virglrenderer/-/archive/${VIRGL_TAG}/virglrenderer-${VIRGL_TAG}.tar.gz"
VIRGL_SHA256="09d000623fbdb966cb604eb48c962a0815e8142383e6066d6494809335b76dbb"

LIBKRUN_VER="1.19.8"
LIBKRUN_URL="https://github.com/containers/libkrun/archive/refs/tags/v${LIBKRUN_VER}.tar.gz"
LIBKRUN_SHA256="8896c71117462f868f41d26efd157c3270091814eaab3af27ca70c6857a85eb2"

PKGCONF_VER="2.3.0"
PKGCONF_URL="https://distfiles.dereferenced.org/pkgconf/pkgconf-${PKGCONF_VER}.tar.xz"

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix)
      PREFIX="${2:?--prefix needs a directory}"
      shift 2
      ;;
    --work)
      W="${2:?--work needs a directory}"
      shift 2
      ;;
    --homebrew-prefix)
      HOMEBREW_PREFIX="${2:?--homebrew-prefix needs a directory}"
      shift 2
      ;;
    --jobs)
      JOBS="${2:?--jobs needs a number}"
      shift 2
      ;;
    --extra-patch)
      EXTRA_PATCHES+=("${2:?--extra-patch needs a patch file}")
      shift 2
      ;;
    -h | --help)
      sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "build-libkrun.sh: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || {
  echo "build-libkrun.sh: requires arm64 macOS" >&2
  exit 1
}
[ -f "$PATCH_TOMBSTONE" ] || {
  echo "build-libkrun.sh: missing patch $PATCH_TOMBSTONE" >&2
  exit 1
}
for req in \
  "$HOMEBREW_PREFIX/bin/krunkit" \
  "$HOMEBREW_PREFIX/opt/libepoxy/lib/pkgconfig/epoxy.pc" \
  "$HOMEBREW_PREFIX/opt/molten-vk/lib/libMoltenVK.dylib" \
  "$HOMEBREW_PREFIX/opt/libkrunfw/lib/libkrunfw.5.dylib"; do
  [ -e "$req" ] || {
    echo "build-libkrun.sh: missing $req (install with: brew install krunkit)" >&2
    exit 1
  }
done

mkdir -p "$W" "$PREFIX"
W="$(cd "$W" && pwd)"
PREFIX="$(cd "$PREFIX" && pwd)"
cd "$W"

export PATH="$W/tools/bin:$W/venv/bin:$W/cargo/bin:$HOMEBREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin"

fetch_verified() {
  local out="$1" url="$2" expected="${3:-}"
  if [ ! -f "$out" ]; then
    curl -fsSLo "$out.part" "$url"
    mv "$out.part" "$out"
  fi
  if [ -n "$expected" ]; then
    local actual
    actual="$(shasum -a 256 "$out" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
      rm -f "$out"
      echo "build-libkrun.sh: sha256 mismatch for $out (got $actual, expected $expected)" >&2
      exit 1
    fi
  fi
}

# 1. Meson + Ninja in a private venv
if ! [ -x "$W/venv/bin/meson" ] || ! [ -x "$W/venv/bin/ninja" ]; then
  PY="$(command -v python3)"
  rm -rf "$W/venv"
  "$PY" -m venv "$W/venv"
  "$W/venv/bin/pip" install -q --upgrade pip
  "$W/venv/bin/pip" install -q meson ninja
fi

# 2. pkg-config (build pkgconf locally if missing, without touching Homebrew)
if ! command -v pkg-config >/dev/null 2>&1; then
  fetch_verified "pkgconf-${PKGCONF_VER}.tar.xz" "$PKGCONF_URL"
  rm -rf "$W/pkgconf-src"
  mkdir -p "$W/pkgconf-src"
  tar -C "$W/pkgconf-src" --strip-components=1 -xf "pkgconf-${PKGCONF_VER}.tar.xz"
  (
    cd "$W/pkgconf-src"
    ./configure --prefix="$W/tools" --disable-shared >/dev/null
    make -j"$JOBS" >/dev/null
    make install >/dev/null
  )
  ln -sf pkgconf "$W/tools/bin/pkg-config"
fi

# 3. Rust toolchain in $W/{rustup,cargo} if cargo is not already on the system PATH
if [ -x "$W/cargo/bin/cargo" ] || ! command -v cargo >/dev/null 2>&1; then
  export RUSTUP_HOME="$W/rustup"
  export CARGO_HOME="$W/cargo"
  if ! [ -x "$W/cargo/bin/cargo" ]; then
    curl -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal --default-toolchain stable >/dev/null
  fi
fi

# 4. Build patched virglrenderer static library
fetch_verified "virglrenderer-${VIRGL_TAG}.tar.gz" "$VIRGL_URL" "$VIRGL_SHA256"
rm -rf "$W/vr-src" "$W/vr-prefix"
mkdir -p "$W/vr-src"
tar -C "$W/vr-src" --strip-components=1 -xf "virglrenderer-${VIRGL_TAG}.tar.gz"
# -l ignores the 3-space vs 6-space indent delta in vkr_device.c between virglrenderer main and 0.10.4e-krunkit
patch -d "$W/vr-src" -p1 -l --no-backup-if-mismatch -s <"$PATCH_TOMBSTONE"
for kp in "$HERE"/patches/*.patch; do
  [ -f "$kp" ] || continue
  patch -d "$W/vr-src" -p1 --no-backup-if-mismatch -s <"$kp"
done
for ep in ${EXTRA_PATCHES[@]+"${EXTRA_PATCHES[@]}"}; do
  [ -r "$ep" ] || {
    echo "build-libkrun.sh: unreadable extra patch: $ep" >&2
    exit 1
  }
  patch -d "$W/vr-src" -p1 --no-backup-if-mismatch -s <"$ep"
done

LDFLAGS="-L$HOMEBREW_PREFIX/opt/molten-vk/lib${LDFLAGS:+ $LDFLAGS}" \
  CPPFLAGS="-I$HOMEBREW_PREFIX/opt/molten-vk/include${CPPFLAGS:+ $CPPFLAGS}" \
  PKG_CONFIG_PATH="$HOMEBREW_PREFIX/opt/libepoxy/lib/pkgconfig" \
  meson setup "$W/vr-src/build" "$W/vr-src" \
  --prefix="$W/vr-prefix" \
  --buildtype=release \
  -Dvenus=true \
  -Drender-server=false \
  -Ddefault_library=static >/dev/null
ninja -C "$W/vr-src/build" -j"$JOBS" install >"$W/vr-ninja.log" 2>&1 || {
  tail -n 40 "$W/vr-ninja.log" >&2
  exit 1
}

# Static libvirglrenderer needs MoltenVK recorded in its pkg-config Libs (mirrors Homebrew libkrun.rb)
python3 - "$W/vr-prefix/lib/pkgconfig/virglrenderer.pc" "$HOMEBREW_PREFIX/opt/molten-vk/lib" <<'PY'
import pathlib, sys
pc = pathlib.Path(sys.argv[1])
mvk = sys.argv[2]
text = pc.read_text()
old = "Libs: -L${libdir} -lvirglrenderer -lm"
new = f"{old} -L{mvk} -lMoltenVK"
if old not in text:
    sys.exit(f"unexpected virglrenderer.pc format:\n{text}")
pc.write_text(text.replace(old, new, 1))
PY

# 5. Build libkrun (-p libkrun --no-default-features: krunkit boots EFI via krun_set_firmware
#    and does not use the embedded Linux init blob, so no Linux cross-compiler is needed)
fetch_verified "libkrun-${LIBKRUN_VER}.tar.gz" "$LIBKRUN_URL" "$LIBKRUN_SHA256"
rm -rf "$W/libkrun-src"
mkdir -p "$W/libkrun-src"
tar -C "$W/libkrun-src" --strip-components=1 -xf "libkrun-${LIBKRUN_VER}.tar.gz"

XCODE_DEV="$(xcode-select -p)"
export LIBCLANG_PATH="${LIBCLANG_PATH:-$XCODE_DEV/Toolchains/XcodeDefault.xctoolchain/usr/lib}"
export PKG_CONFIG_PATH="$W/vr-prefix/lib/pkgconfig:$HOMEBREW_PREFIX/opt/libepoxy/lib/pkgconfig"
export CARGO_BUILD_JOBS="$JOBS"

(
  cd "$W/libkrun-src"
  RUSTFLAGS="-C link-arg=-Wl,-headerpad_max_install_names -C link-arg=-Wl,-rpath,$HOMEBREW_PREFIX/opt/libkrunfw/lib${RUSTFLAGS:+ $RUSTFLAGS}" \
    cargo build --release -p libkrun -p krun-rutabaga-gfx --no-default-features \
    --features libkrun/blk,libkrun/net,libkrun/gpu,krun-rutabaga-gfx/gpu
)

mkdir -p "$PREFIX/lib" "$PREFIX/include"
DYLIB="$PREFIX/lib/libkrun.${LIBKRUN_VER}.dylib"
install -m 755 "$W/libkrun-src/target/release/libkrun.dylib" "$DYLIB"
install -m 644 "$W/libkrun-src"/include/libkrun*.h "$PREFIX/include/"
ln -sf "libkrun.${LIBKRUN_VER}.dylib" "$PREFIX/lib/libkrun.1.dylib"
ln -sf "libkrun.1.dylib" "$PREFIX/lib/libkrun.dylib"
install_name_tool -id "$PREFIX/lib/libkrun.1.dylib" "$DYLIB"
codesign --force --sign - "$DYLIB"

# 6. Install a local relinked copy of Homebrew's krunkit binary pointing at $PREFIX/lib/libkrun.1.dylib
#    (avoids SIP stripping DYLD_LIBRARY_PATH across shell/launchd boundaries and leaves Homebrew untouched)
mkdir -p "$PREFIX/bin" "$PREFIX/share/krunkit"
if [ -f "$HOMEBREW_PREFIX/share/krunkit/KRUN_EFI.silent.fd" ]; then
  ln -sf "$HOMEBREW_PREFIX/share/krunkit/KRUN_EFI.silent.fd" "$PREFIX/share/krunkit/KRUN_EFI.silent.fd"
fi
cp -f "$HOMEBREW_PREFIX/bin/krunkit" "$PREFIX/bin/krunkit"
chmod 0755 "$PREFIX/bin/krunkit"
install_name_tool -change \
  "$HOMEBREW_PREFIX/opt/libkrun/lib/libkrun.1.dylib" \
  "$PREFIX/lib/libkrun.1.dylib" \
  "$PREFIX/bin/krunkit"
cat >"$W/krunkit.entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.hypervisor</key>
  <true/>
</dict>
</plist>
PLIST
codesign --force --sign - --entitlements "$W/krunkit.entitlements.plist" "$PREFIX/bin/krunkit"

# 7. Verify both patches are embedded and krunkit resolves our libkrun
if ! grep -q "registered tombstone for pipeline object" < <(strings "$DYLIB"); then
  echo "build-libkrun.sh: verification failed: tombstone patch string missing from $DYLIB" >&2
  exit 1
fi
if ! grep -q "unable to reach wait seqno" < <(strings "$DYLIB"); then
  echo "build-libkrun.sh: verification failed: wait-ring-seqno deadlock patch string missing from $DYLIB" >&2
  exit 1
fi
LOADED="$(DYLD_PRINT_LIBRARIES=1 "$PREFIX/bin/krunkit" --version 2>&1 || true)"
if ! grep -Fq "$PREFIX/lib/libkrun" <<<"$LOADED"; then
  echo "build-libkrun.sh: verification failed: krunkit did not load $PREFIX/lib/libkrun:" >&2
  printf '%s\n' "$LOADED" >&2
  exit 1
fi

echo "build-libkrun.sh: installed patched libkrun ${LIBKRUN_VER} + krunkit to ${PREFIX}"
echo "  krunkit: ${PREFIX}/bin/krunkit"
echo "  dylib:   ${DYLIB}"
