#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# CI driver for XNU kernel/kext builds with GCS-backed ccache, DroidVM toolchain
# caching, and prebuilt kernel collection reuse. Uses only curl + python3 + an
# OAuth2 token file (no gcloud CLI required on the runner).
set -euo pipefail

POC=$(cd "$(dirname "$0")/../.." && pwd)
BUCKET=${XNU_CACHE_BUCKET:-}
TOKEN_FILE=${GCS_TOKEN_FILE:-}
CACHE_WRITE=${XNU_CACHE_WRITE:-0}
XNU_ASSERTIONS=${XNU_ASSERTIONS:-1}
AMFI_PLATFORM=${AMFI_PLATFORM:-27}
BUILD_FREE_KC=${BUILD_FREE_KC:-0}
BUILD_APPLE_KC=${BUILD_APPLE_KC:-0}
FORCE_KC=${FORCE_KC:-false}
KC_OUT_TAR=${KC_OUT_TAR:-}
BUILD_LOG=${BUILD_LOG:-${RUNNER_TEMP:-/tmp}/build.log}
FREE_KC_LOG=${FREE_KC_LOG:-${RUNNER_TEMP:-/tmp}/free-kc.log}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 12)}
export XNU_ASSERTIONS AMFI_PLATFORM JOBS

has_gcs() { [ -n "$BUCKET" ] && [ -n "$TOKEN_FILE" ] && [ -s "$TOKEN_FILE" ]; }
gcs_token() { tr -d '\r\n' < "$TOKEN_FILE"; }
gcs_url() { printf 'https://storage.googleapis.com/%s/%s' "$BUCKET" "$1"; }
gcs_exists() {
  curl -fsSI -H "Authorization: Bearer $(gcs_token)" "$(gcs_url "$1")" >/dev/null 2>&1
}
gcs_get() {
  curl -fsS --retry 3 --retry-delay 2 -H "Authorization: Bearer $(gcs_token)" "$(gcs_url "$1")" -o "$2"
}
gcs_put() {
  curl -fsS --retry 3 --retry-delay 2 -X PUT -T "$1" \
    -H "Authorization: Bearer $(gcs_token)" \
    -H "Content-Type: application/octet-stream" \
    "$(gcs_url "$2")" >/dev/null
}

say() { echo "$(date -u +%T) [xnu-cache] $*"; }

# Resolve DroidVM revision + cache keys before installing any heavy packages
DVM_REV=${DVM_REV:-$(git ls-remote https://github.com/Droid-VM/macOS-DroidVM HEAD | awk '{print $1}')}
[ -n "$DVM_REV" ] || { echo "failed to resolve DroidVM HEAD" >&2; exit 1; }
export DVM_REV
# shellcheck disable=SC1091
OS_ID=$(. /etc/os-release 2>/dev/null && printf '%s-%s' "${ID:-linux}" "${VERSION_ID:-0}" || echo linux-0)
ARCH=$(uname -m)
CLANG_MAJOR="llvm-21"

toolchain_key=""
ccache_key=""
kernel_input_key=""
apple_kc_sha256=""
eval "$(python3 "$POC/scripts/ci/kernel-cache-key.py" \
  --repo "$POC" \
  --arch "$ARCH" \
  --os-id "$OS_ID" \
  --clang-version "$CLANG_MAJOR" \
  --dvm-rev "$DVM_REV" \
  --home-dir "$HOME" \
  --xnu-assertions "$XNU_ASSERTIONS" \
  --amfi-platform "$AMFI_PLATFORM")"

say "keys: toolchain=$toolchain_key ccache=$ccache_key kc=$kernel_input_key dvm=${DVM_REV:0:10} jobs=$JOBS"

# 1. Fast path: reuse prebuilt Apple kernel collection artifact when inputs match
if [ "$BUILD_APPLE_KC" = 1 ] && [ "$FORCE_KC" != true ] && [ -n "$KC_OUT_TAR" ] && has_gcs; then
  kc_obj="kc/v1/${kernel_input_key}/kc.tar.gz"
  if gcs_exists "$kc_obj"; then
    t=$SECONDS
    mkdir -p "$(dirname "$KC_OUT_TAR")"
    gcs_get "$kc_obj" "$KC_OUT_TAR"
    tar_list=$(tar -tzf "$KC_OUT_TAR")
    grep -qx 'kc.bin' <<< "$tar_list" && grep -qx 'kernel.macho' <<< "$tar_list"
    say "prebuilt kernel collection HIT ($kc_obj) in $((SECONDS - t)) s"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
      echo "kc_reused=true" >> "$GITHUB_OUTPUT"
      echo "kernel_input_key=$kernel_input_key" >> "$GITHUB_OUTPUT"
    fi
    exit 0
  fi
  say "prebuilt kernel collection MISS ($kc_obj); building"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "kc_reused=false" >> "$GITHUB_OUTPUT"
  echo "kernel_input_key=$kernel_input_key" >> "$GITHUB_OUTPUT"
fi

sudo mkdir -p /lib/firmware/xnu

# Free runner disk space only when actually building on a small GitHub-hosted disk
free_gb=$(df -BG / 2>/dev/null | awk 'NR==2 {gsub(/G/,"",$4); print $4}' || echo 999)
if [ "${free_gb:-999}" -lt 25 ]; then
  say "low root disk (${free_gb}G free); removing unused toolchains"
  sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/ghc /usr/local/.ghcup /opt/hostedtoolcache || true
fi

# 2. Ensure ccache + zstd (+ lzfse for Apple kc) are installed
need_pkgs=()
command -v ccache >/dev/null 2>&1 || need_pkgs+=(ccache)
command -v zstd >/dev/null 2>&1 || need_pkgs+=(zstd)
if [ "$BUILD_APPLE_KC" = 1 ]; then
  command -v lzfse >/dev/null 2>&1 || need_pkgs+=(lzfse)
fi
if [ "${#need_pkgs[@]}" -gt 0 ]; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_pkgs[@]}" >/dev/null
fi

# 3. Restore or build DroidVM toolchain + headers tree
SKIP_TOOLCHAIN=0
if has_gcs; then
  tc_obj="toolchain/v1/${toolchain_key}/dvm-base.tar.zst"
  if gcs_exists "$tc_obj"; then
    t=$SECONDS
    mkdir -p "$HOME/w"
    rm -rf "$HOME/w/dvm"
    curl -fsS --retry 3 --retry-delay 2 -H "Authorization: Bearer $(gcs_token)" "$(gcs_url "$tc_obj")" \
      | tar --zstd -xf - -C "$HOME/w"
    say "toolchain cache HIT ($tc_obj) in $((SECONDS - t)) s"
    SKIP_TOOLCHAIN=1
  else
    say "toolchain cache MISS ($tc_obj); building toolchain"
    t=$SECONDS
    XNU_TOOLCHAIN_ONLY=1 bash "$POC/scripts/vm-xnu-build.sh" > "${BUILD_LOG}.toolchain" 2>&1 || {
      tail -80 "${BUILD_LOG}.toolchain"; exit 1
    }
    say "toolchain built in $((SECONDS - t)) s"
    SKIP_TOOLCHAIN=1
    if [ "$CACHE_WRITE" = 1 ]; then
      t=$SECONDS
      tc_tmp=$(mktemp "${RUNNER_TEMP:-/tmp}/dvm-base.XXXXXX.tar.zst")
      tar --zstd -cf "$tc_tmp" -C "$HOME/w" dvm
      gcs_put "$tc_tmp" "$tc_obj"
      rm -f "$tc_tmp"
      say "toolchain cached to $tc_obj in $((SECONDS - t)) s"
    fi
  fi
elif [ "$BUILD_APPLE_KC" = 1 ]; then
  XNU_TOOLCHAIN_ONLY=1 bash "$POC/scripts/vm-xnu-build.sh" > "${BUILD_LOG}.toolchain" 2>&1 || {
    tail -80 "${BUILD_LOG}.toolchain"; exit 1
  }
  SKIP_TOOLCHAIN=1
fi

# 4. If building Apple kc, stage kc27.bin BEFORE vm-xnu-rebuild.sh so it runs once
if [ "$BUILD_APPLE_KC" = 1 ]; then
  mkdir -p "$HOME/w/dvm/out/kc"
  kc27="$HOME/w/dvm/out/kc/kc27.bin"
  akc_obj="apple-kc/v1/${apple_kc_sha256}/kc27.bin"
  if has_gcs && gcs_exists "$akc_obj"; then
    t=$SECONDS
    gcs_get "$akc_obj" "$kc27"
    got_sha=$(sha256sum "$kc27" | awk '{print $1}')
    if [ "$got_sha" = "$apple_kc_sha256" ]; then
      say "Apple kc27.bin cache HIT in $((SECONDS - t)) s"
    else
      say "Apple kc27.bin sha mismatch ($got_sha != $apple_kc_sha256); refetching"
      rm -f "$kc27"
    fi
  fi
  if [ ! -s "$kc27" ]; then
    t=$SECONDS
    url=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["ipsw"])' "$POC/scripts/apple-kc/macos.json")
    python3 "$POC/scripts/apple-kc/im4p.py" "$url" "$kc27"
    got_sha=$(sha256sum "$kc27" | awk '{print $1}')
    [ "$got_sha" = "$apple_kc_sha256" ] || { echo "kc27.bin sha mismatch: $got_sha != $apple_kc_sha256" >&2; exit 1; }
    say "Apple kc27.bin fetched in $((SECONDS - t)) s"
    if has_gcs && [ "$CACHE_WRITE" = 1 ]; then
      gcs_put "$kc27" "$akc_obj"
      say "Apple kc27.bin cached to $akc_obj"
    fi
  fi
fi

# 5. Start local HTTP-to-GCS proxy for ccache
PROXY_PID=""
PORT_FILE=""
cleanup() {
  if [ -n "$PROXY_PID" ]; then
    kill "$PROXY_PID" 2>/dev/null || true
    wait "$PROXY_PID" 2>/dev/null || true
  fi
  [ -z "$PORT_FILE" ] || rm -f "$PORT_FILE"
}
trap cleanup EXIT

if has_gcs; then
  PORT_FILE=$(mktemp "${RUNNER_TEMP:-/tmp}/ccache-proxy-port.XXXXXX")
  rm -f "$PORT_FILE"
  proxy_args=(--bucket "$BUCKET" --prefix "ccache/v1/${ccache_key}" --token-file "$TOKEN_FILE" --port 0 --port-file "$PORT_FILE")
  ccache_ro=""
  if [ "$CACHE_WRITE" != 1 ]; then
    proxy_args+=(--read-only)
    ccache_ro="|read-only=true"
  fi
  python3 "$POC/scripts/ci/ccache-gcs-proxy.py" "${proxy_args[@]}" &
  PROXY_PID=$!
  for _ in $(seq 1 100); do
    [ -s "$PORT_FILE" ] && break
    kill -0 "$PROXY_PID" 2>/dev/null || { echo "ccache-gcs-proxy exited early" >&2; exit 1; }
    sleep 0.05
  done
  [ -s "$PORT_FILE" ] || { echo "ccache-gcs-proxy did not bind" >&2; exit 1; }
  PROXY_PORT=$(tr -d '\r\n' < "$PORT_FILE")
  MACOS_CCACHE=$(command -v ccache)
  export MACOS_CCACHE
  export CCACHE_DIR="${RUNNER_TEMP:-/tmp}/ccache"
  export CCACHE_REMOTE_STORAGE="http://127.0.0.1:${PROXY_PORT}|layout=subdirs${ccache_ro}"
  export CCACHE_COMPILERCHECK="%compiler% --version"
  export CCACHE_BASEDIR="$HOME"
  export CCACHE_NOHASHDIR=true
  export CCACHE_SLOPPINESS="pch_defines,time_macros,include_file_mtime,include_file_ctime,file_macro"
  export CCACHE_COMPRESSION=true
  export CCACHE_MAXSIZE=2G
  ccache -z >/dev/null 2>&1 || true
  say "ccache GCS proxy listening on 127.0.0.1:${PROXY_PORT} (write=$CACHE_WRITE)"
fi

# 6. Build kernel + kexts (+ Apple kc if kc27.bin is staged)
t=$SECONDS
XNU_SKIP_TOOLCHAIN="$SKIP_TOOLCHAIN" bash "$POC/scripts/vm-xnu-build.sh" > "$BUILD_LOG" 2>&1 || {
  tail -80 "$BUILD_LOG"; exit 1
}
say "kernel + kexts build finished in $((SECONDS - t)) s"
grep -E '^(applied|wrote|kernel:|collection:)|kext .* failed|vtable check' "$BUILD_LOG" || true
tail -5 "$BUILD_LOG"
if grep -E 'kext .* failed to build' "$BUILD_LOG"; then
  exit 1
fi

# 7. Optional free-kc build (inside the same ccache proxy session)
if [ "$BUILD_FREE_KC" = 1 ]; then
  t=$SECONDS
  bash "$POC/scripts/free-kc/build.sh" > "$FREE_KC_LOG" 2>&1 || {
    tail -60 "$FREE_KC_LOG"; exit 1
  }
  say "free-kc build finished in $((SECONDS - t)) s"
  tail -3 "$FREE_KC_LOG"
fi

# 8. Report ccache + proxy hit statistics
if has_gcs; then
  ccache -s || true
  proxy_stats=$(curl -fsS "http://127.0.0.1:${PROXY_PORT}/_stats" 2>/dev/null || echo "{}")
  say "proxy stats: $proxy_stats"
fi

# 9. Pack and cache Apple kernel collection artifact
if [ "$BUILD_APPLE_KC" = 1 ] && [ -n "$KC_OUT_TAR" ]; then
  test -s /lib/firmware/xnu/kc.bin && test -s /lib/firmware/xnu/kernel.macho
  mkdir -p "$(dirname "$KC_OUT_TAR")"
  sudo tar -czf "$KC_OUT_TAR" -C /lib/firmware/xnu kc.bin kernel.macho
  sha256sum /lib/firmware/xnu/kc.bin /lib/firmware/xnu/kernel.macho
  if has_gcs && [ "$CACHE_WRITE" = 1 ]; then
    kc_obj="kc/v1/${kernel_input_key}/kc.tar.gz"
    t=$SECONDS
    gcs_put "$KC_OUT_TAR" "$kc_obj"
    say "cached prebuilt kernel collection to $kc_obj in $((SECONDS - t)) s"
  fi
fi
