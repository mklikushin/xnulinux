#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# GCE startup script of a canary VM (.github/workflows/canary.yml). Runs as root on the Ubuntu host of a fresh C4A VM
# booted from the production CI image family (radius-ci-xnulinux-macos27, used read-only) and:
#   1. stops the image's CI runner agent (it would power the VM off: this VM has no broker to claim a job from);
#   2. replaces /opt/xnulinux with the change's source tree and, when the change touches the hosted kernel, installs the
#      kernel collection the workflow built (kc.bin, kernel.macho) in /lib/firmware/xnu;
#   3. boots the hosted macOS through xnulinux.service (which builds fki.ko and xnu.ko from that tree);
#   4. in the hosted macOS: tests/hosted/run.sh, memverify, a Swift compile; then N reboots of the hosted system
#      (tools/cloud/boot-cycle.sh's check, run here on the host); then scans the kernel log for panics and stalls;
#   5. uploads summary.json, logs and done.json to the canary bucket and powers off.
# Nothing here has credentials beyond the VM's own service account (canary-vm: objects of the canary bucket only). The
# VM has no external address and no route to the internet: only Google APIs (Private Google Access).
set -uo pipefail
systemctl mask --now xnulinux-ci-agent.service >/dev/null 2>&1 || true
pkill -f ci-runner-agent 2>/dev/null || true
touch /run/xnu-canary-unblocked	# from here on a shutdown is ours: unblock-shutdown.sh lets it go ahead

LOG=/var/log/xnu-canary.log
# (google_metadata_script_runner copies this output to the serial console, where the workflow follows it)
exec > >(tee -a "$LOG") 2>&1
say() { echo "$(date -u +%T) $*"; }

META=http://metadata.google.internal/computeMetadata/v1
md() { curl -fsS -H 'Metadata-Flavor: Google' "$META/$1"; }
token() { md instance/service-accounts/default/token | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])'; }
enc() { python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
gcs_get() {	# gcs_get OBJECT FILE
  curl -fsS --retry 5 --retry-delay 3 -H "Authorization: Bearer $(token)" \
    "https://storage.googleapis.com/storage/v1/b/$BUCKET/o/$(enc "$1")?alt=media" -o "$2"
}
gcs_put() {	# gcs_put FILE OBJECT [TYPE]
  curl -fsS --retry 5 --retry-delay 3 -X POST -H "Authorization: Bearer $(token)" -H "Content-Type: ${3:-text/plain}" \
    --data-binary "@$1" "https://storage.googleapis.com/upload/storage/v1/b/$BUCKET/o?uploadType=media&name=$(enc "$2")" >/dev/null
}

BUCKET=$(md instance/attributes/canary-bucket)
PREFIX=$(md instance/attributes/canary-prefix)
WITH_KC=$(md instance/attributes/canary-kc)
CYCLES=$(md instance/attributes/canary-boot-cycles)
MEM_GIB=$(md instance/attributes/canary-memverify-gib)
OBSERVE=$(md instance/attributes/canary-observe-seconds)
W=/var/tmp/canary; R=$W/results; mkdir -p "$R"
START=$(date +%s)
declare -A RESULT=()
FAILED=0
result() { RESULT[$1]=$2; say "result $1: $2"; [ "$2" = pass ] || [ "$2" = skip ] || FAILED=1; }

GUEST=192.168.77.37
GSSH=(ssh -i /root/.ssh/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
  -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=15 "xnu@$GUEST")
gssh() { "${GSSH[@]}" "$@"; }

finish() {
  set +e
  say "finishing: failed=$FAILED"
  journalctl -k -q -o short-monotonic --no-pager --since @"$START" > "$R/kernel.log" 2>/dev/null
  journalctl -u xnulinux.service -q --no-pager --since @"$START" > "$R/xnulinux.service.log" 2>/dev/null
  cp /var/tmp/xnu-insmod.log "$R/" 2>/dev/null
  find /var/log/xnulinux -name "run-*.log" -newermt "@$START" -exec cp -t "$R/" {} + 2>/dev/null
  {
    printf '{\n  "status": "%s",\n  "elapsed_s": %d,\n' "$([ $FAILED = 0 ] && echo pass || echo fail)" $(( $(date +%s) - START ))
    printf '  "image_source_commit": "%s",\n  "kernel_collection": "%s",\n  "results": {' "${IMAGE_COMMIT:-?}" \
      "$([ "$WITH_KC" = 1 ] && echo built-from-change || echo from-image)"
    sep=; for k in "${!RESULT[@]}"; do printf '%s\n    "%s": "%s"' "$sep" "$k" "${RESULT[$k]}"; sep=,; done
    printf '\n  }\n}\n'
  } > "$R/summary.json"
  for f in "$R"/*; do gcs_put "$f" "$PREFIX/results/$(basename "$f")" || true; done
  gcs_put "$LOG" "$PREFIX/results/canary.log" || true
  cp "$R/summary.json" "$W/done.json"; gcs_put "$W/done.json" "$PREFIX/done.json" application/json
  sync
  systemctl poweroff
}
trap finish EXIT

say "canary: bucket=$BUCKET prefix=$PREFIX kc=$WITH_KC cycles=$CYCLES memverify=${MEM_GIB}GiB"
systemctl stop xnulinux.service 2>/dev/null || true
systemctl reset-failed xnulinux.service 2>/dev/null || true

# --- the change's tree in place of the image's
gcs_get "$PREFIX/src.tar.gz" "$W/src.tar.gz" || { result fetch fail; exit 1; }
IMAGE_COMMIT=$(git -C /opt/xnulinux rev-parse HEAD 2>/dev/null)
say "image tree: $IMAGE_COMMIT"
cd /opt/xnulinux || exit 1
git ls-files -z | xargs -0 rm -f
tar -xzmf "$W/src.tar.gz" -C /opt/xnulinux || { result fetch fail; exit 1; }
K=/lib/modules/$(uname -r)/build
make -s -C "$K" M=/opt/xnulinux/fki-ko clean >/dev/null 2>&1
make -s -C "$K" M=/opt/xnulinux/xnu-ko clean >/dev/null 2>&1
if [ "$WITH_KC" = 1 ]; then
  gcs_get "$PREFIX/kc.tar.gz" "$W/kc.tar.gz" || { result fetch fail; exit 1; }
  mkdir -p "$W/kc"; tar -xzf "$W/kc.tar.gz" -C "$W/kc" || { result fetch fail; exit 1; }
  for f in kc.bin kernel.macho; do
    [ -s "$W/kc/$f" ] || { say "kc artifact has no $f"; result fetch fail; exit 1; }
    install -m 0644 "$W/kc/$f" "/lib/firmware/xnu/$f"
  done
  sha256sum /lib/firmware/xnu/kc.bin /lib/firmware/xnu/kernel.macho
fi
result fetch pass

# --- boot the hosted macOS from this tree (xnulinux-boot.sh builds fki.ko and xnu.ko)
wait_aqua() {	# wait_aqua SECONDS
  local end=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    [ "$(gssh 'launchctl print gui/501 >/dev/null 2>&1 && pgrep -x Dock >/dev/null && echo READY' 2>/dev/null)" = READY ] && return 0
    systemctl is-failed --quiet xnulinux.service && return 1
    sleep 3
  done
  return 1
}
say "starting xnulinux.service"
t=$SECONDS
systemctl start xnulinux.service
if ! wait_aqua 420; then
  say "the hosted system did not reach the desktop"; systemctl status xnulinux.service --no-pager | tail -20
  result boot fail; exit 1
fi
say "desktop up after $((SECONDS - t)) s"
for m in fki xnu; do
  want=$(modinfo -F srcversion "/opt/xnulinux/${m}-ko/${m}.ko" 2>/dev/null); have=$(cat /sys/module/$m/srcversion 2>/dev/null)
  say "$m.ko: built srcversion=${want:-?} loaded=${have:-?}"
  [ -n "$want" ] && [ "$want" = "$have" ] || { say "$m.ko loaded is not the one built from the change"; result modules fail; }
done
[ "${RESULT[modules]:-}" = fail ] || result modules pass
result boot pass

# --- tests in the hosted macOS (independent suites run in parallel)
tar -C /opt/xnulinux/tests -cf - hosted | gssh 'rm -rf ~/canary && mkdir -p ~/canary && tar -xf - -C ~/canary' ||
  { result hosted-tests fail; exit 1; }
say "running hosted-tests and swiftc in parallel"
t_suites=$SECONDS
timeout 900 "${GSSH[@]}" 'cd ~/canary/hosted && sh run.sh' > "$R/hosted-tests.log" 2>&1 &
pid_hosted=$!
timeout 600 "${GSSH[@]}" 'cd ~/canary && printf "let s = (1...1000).reduce(0, +)\nprint(\"SWIFT_OK \\(s)\")\n" > t.swift && swiftc -O t.swift -o t && ./t' \
  > "$R/swift.log" 2>&1 &
pid_swift=$!

if wait "$pid_hosted"; then result hosted-tests pass; else result hosted-tests fail; fi
cat "$R/hosted-tests.log"

wait "$pid_swift" || true
cat "$R/swift.log"
if grep -q 'SWIFT_OK 500500' "$R/swift.log"; then result swift pass; else result swift fail; fi

# Run memverify right after timers.c finishes so 4 GiB memory bandwidth never perturbs timer bounds
say "memverify $MEM_GIB"
timeout 900 "${GSSH[@]}" "cd ~/canary/hosted && clang -O2 -o memverify memverify.c && ./memverify $MEM_GIB" > "$R/memverify.log" 2>&1
cat "$R/memverify.log"
if grep -q ', 0 bad' "$R/memverify.log"; then result memverify pass; else result memverify fail; fi
say "guest suites finished in $((SECONDS - t_suites)) s"

# --- reboots of the hosted system: the desktop comes back each time, and what crashed since that boot
# (the check is tools/cloud/boot-cycle.sh's, run here instead of through vm-ssh/guest-ssh)
# shellcheck disable=SC2016
CHECK='b=$(sysctl -n kern.boottime | sed "s/.*{ sec = \([0-9]*\),.*/\1/"); m=$(( ($(date +%s) - b) / 60 + 1 ))
r=$(find ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports -name "*.ips" -mmin -$m 2>/dev/null | sed "s|.*/||; s/-20[0-9][0-9]-.*//; s/_20[0-9][0-9]-.*//" | sort | uniq -c | awk "{printf \"%s=%s \", \$2, \$1}")
d=$(pgrep -x Dock >/dev/null && echo up || echo DOWN); ws=$(ps -axo etime=,comm= | grep "WindowServer\$" | awk "{print \$1}")
echo "dock=$d windowserver-age=$ws up-min=$m crash-reports: ${r:-none}"'
cycles_ok=1
for i in $(seq 1 "$CYCLES"); do
  timeout 30 "${GSSH[@]}" 'sync; sync' >/dev/null 2>&1
  t=$SECONDS
  systemctl restart xnulinux.service
  if ! wait_aqua 300; then echo "boot $i/$CYCLES: NO DESKTOP after 5 minutes" | tee -a "$R/boot-cycle.log"; cycles_ok=0; break; fi
  sleep "$OBSERVE"
  r=$(timeout 60 "${GSSH[@]}" "$CHECK" 2>&1 | tail -1)
  echo "boot $i/$CYCLES (desktop after $((SECONDS - t - OBSERVE)) s): $r" | tee -a "$R/boot-cycle.log"
  case "$r" in "dock=up "*) ;; *) cycles_ok=0 ;; esac
done
if [ "$CYCLES" = 0 ]; then result boot-cycle skip; elif [ $cycles_ok = 1 ]; then result boot-cycle pass; else result boot-cycle fail; fi

# --- the host's kernel log over the whole run: an XNU panic, a Linux oops or an RCU stall fails the canary
journalctl -k -q --no-pager --since @"$START" > "$W/k.log" 2>/dev/null
grep -aE 'panic\(cpu [0-9]+ caller|Kernel panic|Oops|BUG: |rcu.*(stall|self-detected)|watchdog: BUG|hard LOCKUP' "$W/k.log" \
  | head -40 > "$R/kernel-problems.log"
if [ -s "$R/kernel-problems.log" ]; then cat "$R/kernel-problems.log"; result kernel-log fail; else result kernel-log pass; fi
say "done"
