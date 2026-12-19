#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Tests for metal-plugin per-component cache key isolation (gpu/xnu-cpu-metal/scripts/cache-keys.py)
# and selective component fetching (gpu/xnu-cpu-metal/scripts/fetch-sources.sh).
. "$(dirname "$0")/lib.sh"
sandbox_repo gpu/xnu-cpu-metal/scripts gpu/xnu-cpu-metal/patches gpu/xnu-cpu-metal/src gpu/venus gpu/xnu-drm
P=$T/repo
CK="$P/gpu/xnu-cpu-metal/scripts/cache-keys.py"
HOST="macOS|Xcode 16.0|sdk=15.0"

keys_to() {
  python3 "$CK" --repo "$P" --host "$HOST" > "$1"
}

changed_keys() {
  # Print the key names whose values differ between $1 and $2, sorted.
  python3 - "$1" "$2" <<'PY'
import sys
def load(p):
    return dict(line.strip().split("=", 1) for line in open(p) if "=" in line)
a, b = load(sys.argv[1]), load(sys.argv[2])
diff = sorted(k for k in set(a) | set(b) if a.get(k) != b.get(k))
print(" ".join(diff))
PY
}

# 1. Baseline: all expected keys are emitted
keys_to "$T/base.env"
check "cache-keys.py succeeds and emits all component keys" \
  eval 'grep -q "^llvm_arm64e=" "$T/base.env" &&
        grep -q "^vkloader_arm64=" "$T/base.env" &&
        grep -q "^vkloader_arm64e=" "$T/base.env" &&
        grep -q "^lavapipe_arm64=" "$T/base.env" &&
        grep -q "^lavapipe_arm64e=" "$T/base.env" &&
        grep -q "^m2v_arm64=" "$T/base.env" &&
        grep -q "^m2v_arm64e=" "$T/base.env" &&
        grep -q "^venus_arm64=" "$T/base.env" &&
        grep -q "^venus_arm64e=" "$T/base.env"'

# 2. Editing bundle plugin code invalidates zero component keys
echo "// touch" >> "$P/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm"
keys_to "$T/after_bundle.env"
check "bundle plugin change invalidates zero component keys" \
  [ -z "$(changed_keys "$T/base.env" "$T/after_bundle.env")" ]

# 3. Editing a metal2vulkan patch invalidates only m2v_arm64 and m2v_arm64e
cp "$T/after_bundle.env" "$T/prev.env"
echo "# test patch" > "$P/gpu/xnu-cpu-metal/patches/metal2vulkan/9999-test.patch"
keys_to "$T/after_m2v.env"
check "metal2vulkan patch invalidates only m2v_arm64 and m2v_arm64e" \
  [ "$(changed_keys "$T/prev.env" "$T/after_m2v.env")" = "m2v_arm64 m2v_arm64e" ]

# 4. Editing rust-pac-rewrite.py invalidates only m2v_arm64e (not m2v_arm64)
cp "$T/after_m2v.env" "$T/prev.env"
echo "# touch" >> "$P/gpu/xnu-cpu-metal/scripts/rust-pac-rewrite.py"
keys_to "$T/after_pac.env"
check "rust-pac-rewrite.py change invalidates only m2v_arm64e" \
  [ "$(changed_keys "$T/prev.env" "$T/after_pac.env")" = "m2v_arm64e" ]

# 5. Editing build-llvm-arm64e.sh invalidates llvm_arm64e and lavapipe_arm64e (not lavapipe_arm64)
cp "$T/after_pac.env" "$T/prev.env"
echo "# touch" >> "$P/gpu/xnu-cpu-metal/scripts/build-llvm-arm64e.sh"
keys_to "$T/after_llvm.env"
check "build-llvm-arm64e.sh change invalidates llvm_arm64e and lavapipe_arm64e only" \
  [ "$(changed_keys "$T/prev.env" "$T/after_llvm.env")" = "lavapipe_arm64e llvm_arm64e" ]

# 6. Editing a mesa patch invalidates only lavapipe_arm64 and lavapipe_arm64e
cp "$T/after_llvm.env" "$T/prev.env"
echo "# test patch" > "$P/gpu/xnu-cpu-metal/patches/mesa/9999-test.patch"
keys_to "$T/after_mesa.env"
check "mesa patch invalidates only lavapipe_arm64 and lavapipe_arm64e" \
  [ "$(changed_keys "$T/prev.env" "$T/after_mesa.env")" = "lavapipe_arm64 lavapipe_arm64e" ]

# 7. Editing a venus patch invalidates only venus_arm64 and venus_arm64e
cp "$T/after_mesa.env" "$T/prev.env"
echo "# test patch" > "$P/gpu/venus/patches/9999-test.patch"
keys_to "$T/after_venus.env"
check "venus patch invalidates only venus_arm64 and venus_arm64e" \
  [ "$(changed_keys "$T/prev.env" "$T/after_venus.env")" = "venus_arm64 venus_arm64e" ]

# 8. Editing darwin-target-flags.txt invalidates only venus_arm64 and venus_arm64e
cp "$T/after_venus.env" "$T/prev.env"
echo "-mcpu=generic -march=armv8.2-a+pauth" > "$P/scripts/darwin-target-flags.txt"
keys_to "$T/after_flags.env"
check "darwin-target-flags.txt change invalidates only venus_arm64 and venus_arm64e" \
  [ "$(changed_keys "$T/prev.env" "$T/after_flags.env")" = "venus_arm64 venus_arm64e" ]

# 9. Cargo target/ artifacts inside src/xnu-m2v-bridge do not perturb keys
cp "$T/after_flags.env" "$T/prev.env"
mkdir -p "$P/gpu/xnu-cpu-metal/src/xnu-m2v-bridge/target/release"
echo "obj" > "$P/gpu/xnu-cpu-metal/src/xnu-m2v-bridge/target/release/dummy.o"
keys_to "$T/after_target.env"
check "Cargo target/ artifacts are ignored by cache-keys.py" \
  [ -z "$(changed_keys "$T/prev.env" "$T/after_target.env")" ]

# 10. fetch-sources.sh selective fetch fetches only the requested component and rejects unknown names
stub git <<'EOF'
[ "$1" != -C ] || { [ "$3" != init ] || mkdir -p "$2/.git"; }
EOF
stub curl <<'EOF'
echo "curl called unexpectedly" >&2; exit 99
EOF
stub patch < /dev/null
: > "$T/calls"
/bin/bash "$P/gpu/xnu-cpu-metal/scripts/fetch-sources.sh" metal2vulkan > "$T/out" 2>&1; s=$?
check "fetch-sources.sh metal2vulkan fetches only metal2vulkan (no curl, no llvm/vulkan-loader)" \
  eval '[ $s = 0 ] && called "^git -C metal2vulkan " && ! called "^git -C llvm-project " && ! called "^git -C Vulkan-Loader " && ! called "^curl "'
/bin/bash "$P/gpu/xnu-cpu-metal/scripts/fetch-sources.sh" bogus > "$T/out" 2>&1; s=$?
check "fetch-sources.sh rejects an unknown component name" [ $s != 0 ]

finish
