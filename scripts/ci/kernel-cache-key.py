#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Compute deterministic cache keys for XNU kernel, kext, and toolchain builds."""

import argparse
import hashlib
import json
import os
from pathlib import Path


def hash_file(h: "hashlib._Hash", label: str, path: Path) -> None:
    h.update(f"file:{label}\0".encode("utf-8"))
    h.update(path.read_bytes())
    h.update(b"\0")


def hash_tree(h: "hashlib._Hash", label: str, root: Path) -> None:
    h.update(f"tree:{label}\0".encode("utf-8"))
    if not root.exists():
        return
    entries: list[tuple[str, Path]] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d != "__pycache__")
        for name in sorted(filenames):
            if name.endswith(".pyc"):
                continue
            p = Path(dirpath) / name
            entries.append((p.relative_to(root).as_posix(), p))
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
            label, path = val
            hash_tree(h, label, path)
        else:
            raise ValueError(f"unknown kind: {kind}")
    return h.hexdigest()[:16]


def compute_keys(
    repo: Path,
    *,
    arch: str,
    os_id: str,
    clang_version: str,
    dvm_rev: str,
    home_dir: str,
    xnu_assertions: str,
    amfi_platform: str,
) -> dict[str, str]:
    toolchain_key = "ktc-v1-" + digest([
        ("text", ("arch", arch)),
        ("text", ("os_id", os_id)),
        ("text", ("clang_version", clang_version)),
        ("text", ("dvm_rev", dvm_rev)),
        ("text", ("home_dir", home_dir)),
        ("file", ("scripts/vm-xnu-build.sh", repo / "scripts/vm-xnu-build.sh")),
    ])

    ccache_key = "kcc-v1-" + digest([
        ("text", ("toolchain_key", toolchain_key)),
        ("text", ("xnu_assertions", xnu_assertions)),
        ("file", ("scripts/darwin-target-flags.txt", repo / "scripts/darwin-target-flags.txt")),
    ])

    kernel_input_key = "kkc-v1-" + digest([
        ("text", ("toolchain_key", toolchain_key)),
        ("text", ("xnu_assertions", xnu_assertions)),
        ("text", ("amfi_platform", amfi_platform)),
        ("tree", ("xnu-patches", repo / "xnu-patches")),
        ("tree", ("kexts", repo / "kexts")),
        ("file", ("scripts/vm-xnu-build.sh", repo / "scripts/vm-xnu-build.sh")),
        ("file", ("scripts/vm-xnu-rebuild.sh", repo / "scripts/vm-xnu-rebuild.sh")),
        ("file", ("scripts/darwin-target-flags.txt", repo / "scripts/darwin-target-flags.txt")),
        ("tree", ("scripts/free-kc", repo / "scripts/free-kc")),
        ("tree", ("scripts/kclink", repo / "scripts/kclink")),
        ("tree", ("scripts/apple-kc", repo / "scripts/apple-kc")),
        ("file", ("scripts/kc-amfi-platform.py", repo / "scripts/kc-amfi-platform.py")),
    ])

    macos_json = json.loads((repo / "scripts/apple-kc/macos.json").read_text(encoding="utf-8"))
    apple_kc_sha256 = macos_json["kernelcache_sha256"]

    return {
        "toolchain_key": toolchain_key,
        "ccache_key": ccache_key,
        "kernel_input_key": kernel_input_key,
        "apple_kc_sha256": apple_kc_sha256,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Compute kernel/kext CI cache keys")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--arch", required=True)
    parser.add_argument("--os-id", required=True)
    parser.add_argument("--clang-version", required=True)
    parser.add_argument("--dvm-rev", required=True)
    parser.add_argument("--home-dir", default="/home/runner")
    parser.add_argument("--xnu-assertions", default="1")
    parser.add_argument("--amfi-platform", default="27")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    keys = compute_keys(
        args.repo,
        arch=args.arch,
        os_id=args.os_id,
        clang_version=args.clang_version,
        dvm_rev=args.dvm_rev,
        home_dir=args.home_dir,
        xnu_assertions=args.xnu_assertions,
        amfi_platform=args.amfi_platform,
    )
    if args.json:
        print(json.dumps(keys, indent=2, sort_keys=True))
    else:
        for k, v in sorted(keys.items()):
            print(f"{k}={v}")


if __name__ == "__main__":
    main()
