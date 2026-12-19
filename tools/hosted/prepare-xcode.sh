#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Inside hosted macOS, run "system" as root, then "metal" in the build user's login.
set -eu
unset DEVELOPER_DIR
case "${1:-}" in
system)
  if [[ $EUID != 0 ]]; then
    echo "Run the system step as root" >&2
    exit 2
  fi
  xcodebuild -license check
  if ! xcodebuild -checkFirstLaunchStatus; then
    xcodebuild -runFirstLaunch
    xcodebuild -checkFirstLaunchStatus
  fi
  ;;
metal)
  if [[ $EUID == 0 ]]; then
    echo "Run the metal step in the build user's login session" >&2
    exit 2
  fi
  xcodebuild -checkFirstLaunchStatus
  xcodebuild -downloadComponent MetalToolchain
  # Download completion can precede the per-user mount by several seconds.
  for _ in {1..15}; do
    if xcrun metal --version 2>/dev/null; then exit 0; fi
    sleep 2
  done
  xcrun metal --version
  ;;
*)
  echo "usage: prepare-xcode.sh system|metal" >&2
  exit 2
  ;;
esac
