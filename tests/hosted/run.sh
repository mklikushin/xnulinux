#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In the hosted macOS: build keys.c and exc.m as arm64 and as arm64e, run them, and compare with what a real Apple silicon
# Mac gives: plain arm64 processes run with all four pointer-authentication keys off, arm64e ones with all four on, and
# both catch 50 of 50 exceptions. Copy this directory into the guest and run: sh run.sh
# A guest with no compiler (a disk built on Linux has none): build the four programs where there is one, with the two
# clang lines below, name them keys-arm64, keys-arm64e, exc-arm64, exc-arm64e, and give their folder: sh run.sh FOLDER
# Then timers.c: one-second waits take a second (the 24 MHz counter macOS expects; prebuilt name: timers-arm64).
# Prints "hosted tests: pass" and exits 0, or says which check failed and exits 1.
# Independent suites (arm64, arm64e, timers) run in parallel and report in deterministic order.
set -u
cd "$(dirname "$0")" || exit 1
P=${1:-}; O=$(mktemp -d); trap 'rm -rf "$O"' EXIT; bad=0

run_arch() {
  local a=$1 want b=0
  check() {
    if [ "$2" = "$3" ]; then echo "ok   $1: $2"
    else echo "FAIL $1: got '$2', expected '$3'"; b=1; fi
  }
  if [ -n "$P" ]; then
    cp "$P/keys-$a" "$P/exc-$a" "$O/" || { echo "FAIL no prebuilt keys-$a and exc-$a in $P"; return 1; }
  else
    if ! { clang -arch "$a" -o "$O/keys-$a" keys.c && clang -arch "$a" -framework Foundation -o "$O/exc-$a" exc.m; }; then
      echo "FAIL build $a"; return 1
    fi
  fi
  [ "$a" = arm64 ] && want="IA off  IB off  DA off  DB off" || want="IA ON  IB ON  DA ON  DB ON"
  check "keys $a" "$("$O/keys-$a")" "$want"
  check "exc $a" "$("$O/exc-$a" 2>&1 | tail -1)" "caught 50 of 50 exceptions"
  return $b
}

run_timers() {
  # the counter as macOS expects it: one-second waits take a second through every interface (timers.c)
  if [ -n "$P" ]; then
    cp "$P/timers-arm64" "$O/" 2>/dev/null || { echo "skip timers: no prebuilt timers-arm64 in $P"; return 0; }
  else
    clang -arch arm64 -o "$O/timers-arm64" timers.c || { echo "FAIL build timers"; return 1; }
  fi
  "$O/timers-arm64"
}

run_arch arm64 > "$O/arm64.out" 2>&1 & p_arm64=$!
run_arch arm64e > "$O/arm64e.out" 2>&1 & p_arm64e=$!
run_timers > "$O/timers.out" 2>&1 & p_timers=$!

wait "$p_arm64" || bad=1
wait "$p_arm64e" || bad=1
wait "$p_timers" || bad=1

cat "$O/arm64.out" "$O/arm64e.out" "$O/timers.out"
if [ $bad = 0 ]; then echo "hosted tests: pass"; else echo "hosted tests: FAIL"; exit 1; fi
