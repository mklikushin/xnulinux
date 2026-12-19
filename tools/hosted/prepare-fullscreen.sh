#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Run before GUI tests, as the logged-in user of a disposable hosted guest.
set -eu
case "${1-}" in
"" | --repair) ;;
*)
  echo "usage: $0 [--repair]" >&2; exit 1
  ;;
esac
if ((UID == 0 || $# > 1)); then
  echo "Run as the desktop user with at most one option (--repair)." >&2
  exit 1
fi
launchctl print "gui/$UID" >/dev/null
work=$(mktemp -d)
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
clang -fobjc-arc -framework Cocoa "$(dirname "$0")/check-fullscreen.m" -o "$work/check"
status=0
"$work/check" || status=$?
if [[ $status != 2 || ${1-} != --repair ]]; then
  exit "$status"
fi
# Let Dock clean up its Spaces state on exit. A forced kickstart left
# fullscreen transitions stalled on an affected macOS 27.3 guest.
echo "Restarting the desktop user's Dock" >&2
pkill -TERM -u "$UID" -x Dock
sleep 5
status=0
"$work/check" || status=$?
if [[ $status != 2 ]]; then
  exit "$status"
fi
# Some login sessions still show missed WindowServer pings after Dock exits.
echo "Reconnecting the desktop user's universalaccessd" >&2
launchctl kickstart -k "gui/$UID/com.apple.universalaccessd"
sleep 2
"$work/check"
