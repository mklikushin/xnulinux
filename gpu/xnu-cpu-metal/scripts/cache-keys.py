#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Compute per-component, per-arch cache keys for XnuCpuMetal.bundle builds.

Each key hashes only the inputs that affect that specific component and
architecture, so editing one component's patches or build script rebuilds only
that component (and any component that links against it).
"""

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path

CACHE_SCHEMA = "mp-v1"


def require_lines(path: Path, pattern: str, label: str) -> str:
    text = path.read_text(encoding="utf-8")
    matches = [line.strip() for line in text.splitlines() if re.search(pattern, line)]
    if not matches:
        raise SystemExit(f"cache-keys.py: missing {label} matching /{pattern}/ in {path}")
    return "\n".join(matches)


def hash_file(h: "hashlib._Hash", rel: str, path: Path) -> None:
    h.update(f"file:{rel}\0".encode("utf-8"))
    h.update(path.read_bytes())
    h.update(b"\0")


def hash_tree(h: "hashlib._Hash", root: Path, label: str, exclude_dirs: set[str] = frozenset()) -> None:
    h.update(f"tree:{label}\0".encode("utf-8"))
    if not root.exists():
        return
    entries: list[tuple[str, Path]] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in exclude_dirs)
        for name in sorted(filenames):
            p = Path(dirpath) / name
            rel = p.relative_to(root).as_posix()
            entries.append((rel, p))
    entries.sort(key=lambda item: item[0])
    for rel, p in entries:
        hash_file(h, f"{label}/{rel}", p)


def digest(parts: list[tuple[str, object]]) -> str:
    h = hashlib.sha256()
    for kind, val in parts:
        if kind == "text":
            label, content = val
            h.update(f"text:{label}\0{content}\0".encode("utf-8"))
        elif kind == "file":
            label, path = val
            hash_file(h, label, path)
        elif kind == "tree":
            label, path, excludes = val
            hash_tree(h, path, label, excludes)
        else:
            raise ValueError(f"unknown part kind: {kind}")
    return h.hexdigest()[:16]


def compute_keys(repo_root: Path, host: str) -> dict[str, str]:
    metal = repo_root / "gpu" / "xnu-cpu-metal"
    scripts = metal / "scripts"
    patches = metal / "patches"
    venus = repo_root / "gpu" / "venus"
    drm = repo_root / "gpu" / "xnu-drm"
    fetch = scripts / "fetch-sources.sh"
    setup_deps = scripts / "setup-deps.sh"

    pin_m2v = require_lines(fetch, r"\bgit_at\s+metal2vulkan\b", "metal2vulkan pin")
    pin_vkloader = require_lines(fetch, r"\bgit_at\s+Vulkan-Loader\b", "Vulkan-Loader pin")
    pin_llvm = require_lines(fetch, r"\bgit_at\s+llvm-project\b", "llvm-project pin")
    pin_adreno = require_lines(fetch, r"\bgit_at\s+AdrenoMetal\b", "AdrenoMetal pin")
    pin_mesa = require_lines(fetch, r"mesa-[0-9].*\.tar\.xz", "mesa tarball pin")
    pin_vk_hdr = require_lines(setup_deps, r"^VK=", "Vulkan-Headers version")
    pin_rust_arm64 = require_lines(scripts / "build-m2v.sh", r"RUSTUP_TOOLCHAIN=", "arm64 Rust toolchain")
    pin_rust_arm64e = require_lines(scripts / "build-m2v-arm64e.sh", r"RUSTUP_TOOLCHAIN=", "arm64e Rust toolchain")

    keys: dict[str, str] = {}

    llvm_arm64e_hash = digest([
        ("text", ("host", host)),
        ("text", ("pin_llvm", pin_llvm)),
        ("file", ("build-llvm-arm64e.sh", scripts / "build-llvm-arm64e.sh")),
    ])
    keys["llvm_arm64e"] = f"{CACHE_SCHEMA}-llvm-arm64e-{llvm_arm64e_hash}"

    for arch in ("arm64", "arm64e"):
        h = digest([
            ("text", ("host", host)),
            ("text", ("arch", arch)),
            ("text", ("pin_vkloader", pin_vkloader)),
            ("text", ("pin_vk_hdr", pin_vk_hdr)),
            ("file", ("build-vkloader-arm64e.sh", scripts / "build-vkloader-arm64e.sh")),
            ("tree", ("patches/Vulkan-Loader", patches / "Vulkan-Loader", frozenset())),
        ])
        keys[f"vkloader_{arch}"] = f"{CACHE_SCHEMA}-vkloader-{arch}-{h}"

    keys["lavapipe_arm64"] = f"{CACHE_SCHEMA}-lavapipe-arm64-" + digest([
        ("text", ("host", host)),
        ("text", ("arch", "arm64")),
        ("text", ("pin_mesa", pin_mesa)),
        ("file", ("build-lavapipe.sh", scripts / "build-lavapipe.sh")),
        ("tree", ("patches/mesa", patches / "mesa", frozenset())),
    ])

    keys["lavapipe_arm64e"] = f"{CACHE_SCHEMA}-lavapipe-arm64e-" + digest([
        ("text", ("host", host)),
        ("text", ("arch", "arm64e")),
        ("text", ("llvm_arm64e", keys["llvm_arm64e"])),
        ("text", ("pin_mesa", pin_mesa)),
        ("file", ("build-lavapipe-arm64e.sh", scripts / "build-lavapipe-arm64e.sh")),
        ("tree", ("patches/mesa", patches / "mesa", frozenset())),
    ])

    bridge = metal / "src" / "xnu-m2v-bridge"
    keys["m2v_arm64"] = f"{CACHE_SCHEMA}-m2v-arm64-" + digest([
        ("text", ("host", host)),
        ("text", ("arch", "arm64")),
        ("text", ("pin_m2v", pin_m2v)),
        ("file", ("build-m2v.sh", scripts / "build-m2v.sh")),
        ("tree", ("patches/metal2vulkan", patches / "metal2vulkan", frozenset())),
        ("tree", ("src/xnu-m2v-bridge", bridge, {"target"})),
    ])

    keys["m2v_arm64e"] = f"{CACHE_SCHEMA}-m2v-arm64e-" + digest([
        ("text", ("host", host)),
        ("text", ("arch", "arm64e")),
        ("text", ("pin_m2v", pin_m2v)),
        ("text", ("pin_adreno", pin_adreno)),
        ("text", ("pin_vk_hdr", pin_vk_hdr)),
        ("file", ("build-m2v-arm64e.sh", scripts / "build-m2v-arm64e.sh")),
        ("file", ("rust-pac-rewrite.py", scripts / "rust-pac-rewrite.py")),
        ("tree", ("patches/metal2vulkan", patches / "metal2vulkan", frozenset())),
        ("tree", ("src/xnu-m2v-bridge", bridge, {"target"})),
    ])

    keys["cargo_registry"] = f"{CACHE_SCHEMA}-cargo-registry-" + digest([
        ("file", ("Cargo.toml", bridge / "Cargo.toml")),
        ("file", ("Cargo.lock", bridge / "Cargo.lock")),
    ])

    keys["cargo_arm64"] = f"{CACHE_SCHEMA}-cargo-arm64-" + digest([
        ("text", ("host", host)),
        ("text", ("pin_rust_arm64", pin_rust_arm64)),
        ("file", ("Cargo.toml", bridge / "Cargo.toml")),
        ("file", ("Cargo.lock", bridge / "Cargo.lock")),
    ])

    keys["cargo_arm64e"] = f"{CACHE_SCHEMA}-cargo-arm64e-" + digest([
        ("text", ("host", host)),
        ("text", ("pin_rust_arm64e", pin_rust_arm64e)),
        ("file", ("Cargo.toml", bridge / "Cargo.toml")),
        ("file", ("Cargo.lock", bridge / "Cargo.lock")),
    ])

    for arch in ("arm64", "arm64e"):
        h = digest([
            ("text", ("host", host)),
            ("text", ("arch", arch)),
            ("file", ("gpu/venus/build-darwin.sh", venus / "build-darwin.sh")),
            ("tree", ("gpu/venus/patches", venus / "patches", frozenset())),
            ("tree", ("gpu/xnu-drm/darwin", drm / "darwin", frozenset())),
            ("file", ("gpu/xnu-drm/xnudrm_proto.h", drm / "xnudrm_proto.h")),
            ("file", ("scripts/darwin-target-flags.txt", repo_root / "scripts" / "darwin-target-flags.txt")),
        ])
        keys[f"venus_{arch}"] = f"{CACHE_SCHEMA}-venus-{arch}-{h}"

    return keys


def main() -> None:
    parser = argparse.ArgumentParser(description="Compute per-component metal-plugin cache keys")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[3])
    parser.add_argument("--host", required=True, help="Host/Xcode/SDK fingerprint string")
    parser.add_argument("--json", action="store_true", help="Print keys as JSON")
    args = parser.parse_args()

    keys = compute_keys(args.repo, args.host)
    if args.json:
        print(json.dumps(keys, indent=2, sort_keys=True))
    else:
        for k, v in sorted(keys.items()):
            print(f"{k}={v}")


if __name__ == "__main__":
    main()
