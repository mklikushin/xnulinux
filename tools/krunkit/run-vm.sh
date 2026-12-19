#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Manage a krunkit + gvproxy arm64 Linux VM on an Apple Silicon Mac (no sudo, no Tart).
# Supports running multiple concurrent VMs with distinct --state dirs, --ssh-port values,
# and APFS clone (`cp -c`) disk images.
#
# Usage:
#   tools/krunkit/run-vm.sh start --state DIR --disk IMG [options]
#   tools/krunkit/run-vm.sh stop  --state DIR
#   tools/krunkit/run-vm.sh status --state DIR
#
# Options for start:
#   --state DIR            per-VM state directory (logs, pids, sockets, efi-vars) [required]
#   --disk FILE            raw disk image path [required]
#   --seed-iso FILE        optional cloud-init seed ISO (attached as second disk)
#   --krunkit BIN          krunkit binary [default: $KRUNKIT or $HOME/.local/krunkit-patched/bin/krunkit]
#   --gvproxy BIN          gvproxy binary [default: $GVPROXY or gvproxy on PATH]
#   --firmware FILE        EFI firmware path [optional; defaults to krunkit's ../share/krunkit/KRUN_EFI.silent.fd]
#   --cpus N               vCPU count [default: 4]
#   --memory MIB           RAM in MiB [default: 14336]
#   --ssh-port PORT        host 127.0.0.1 port forwarded to guest:22 [default: 2223]
#   --mac XX:XX:XX:XX:XX:XX  virtio-net MAC [default: generated once and persisted in STATE/mac]
#   --width N              virtio-gpu width [default: 1280]
#   --height N             virtio-gpu height [default: 800]
#   --krun-log-level N     libkrun log level 0..5 [default: 2]
#   --timeout SEC          seconds to wait for gvproxy DHCP lease [default: 120]
set -euo pipefail

show_help() { sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'; }

CMD="${1:-}"
case "$CMD" in
  start | stop | status) shift ;;
  -h | --help | "")
    show_help
    [ -n "$CMD" ] && exit 0 || exit 2
    ;;
  *)
    echo "run-vm.sh: unknown command '$CMD' (expected start, stop, or status)" >&2
    exit 2
    ;;
esac

STATE=""
DISK=""
SEED_ISO=""
KRUNKIT="${KRUNKIT:-$HOME/.local/krunkit-patched/bin/krunkit}"
GVPROXY="${GVPROXY:-gvproxy}"
FIRMWARE=""
CPUS=4
MEMORY=14336
SSH_PORT=2223
MAC=""
WIDTH=1280
HEIGHT=800
KRUN_LOG_LEVEL=2
TIMEOUT=120

while [ $# -gt 0 ]; do
  case "$1" in
    --state)
      STATE="${2:?--state needs a directory}"
      shift 2
      ;;
    --disk)
      DISK="${2:?--disk needs a path}"
      shift 2
      ;;
    --seed-iso)
      SEED_ISO="${2:?--seed-iso needs a path}"
      shift 2
      ;;
    --krunkit)
      KRUNKIT="${2:?--krunkit needs a path}"
      shift 2
      ;;
    --gvproxy)
      GVPROXY="${2:?--gvproxy needs a path}"
      shift 2
      ;;
    --firmware)
      FIRMWARE="${2:?--firmware needs a path}"
      shift 2
      ;;
    --cpus)
      CPUS="${2:?--cpus needs a number}"
      shift 2
      ;;
    --memory)
      MEMORY="${2:?--memory needs MiB}"
      shift 2
      ;;
    --ssh-port)
      SSH_PORT="${2:?--ssh-port needs a port}"
      shift 2
      ;;
    --mac)
      MAC="${2:?--mac needs a MAC address}"
      shift 2
      ;;
    --width)
      WIDTH="${2:?--width needs pixels}"
      shift 2
      ;;
    --height)
      HEIGHT="${2:?--height needs pixels}"
      shift 2
      ;;
    --krun-log-level)
      KRUN_LOG_LEVEL="${2:?--krun-log-level needs 0..5}"
      shift 2
      ;;
    --timeout)
      TIMEOUT="${2:?--timeout needs seconds}"
      shift 2
      ;;
    -h | --help)
      show_help
      exit 0
      ;;
    *)
      echo "run-vm.sh: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

[ -n "$STATE" ] || {
  echo "run-vm.sh: --state DIR is required" >&2
  exit 2
}

pid_alive() {
  local f="$1" pid
  [ -f "$f" ] || return 1
  pid="$(cat "$f" 2>/dev/null || true)"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

stop_pid() {
  local f="$1" pid
  [ -f "$f" ] || return 0
  pid="$(cat "$f" 2>/dev/null || true)"
  rm -f "$f"
  [ -n "$pid" ] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 75); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.2
  done
  kill -KILL "$pid" 2>/dev/null || true
}

if [ "$CMD" = status ]; then
  if pid_alive "$STATE/krunkit.pid"; then
    echo "running krunkit=$(cat "$STATE/krunkit.pid") gvproxy=$(cat "$STATE/gvproxy.pid" 2>/dev/null || echo none) ssh_port=$(cat "$STATE/ssh_port" 2>/dev/null || echo unknown)"
    exit 0
  else
    echo "stopped"
    exit 1
  fi
fi

if [ "$CMD" = stop ]; then
  stop_pid "$STATE/krunkit.pid"
  stop_pid "$STATE/gvproxy.pid"
  rm -f "$STATE/gv.sock" "$STATE/gvapi.sock" "$STATE/rest.sock"
  exit 0
fi

# CMD == start
[ -n "$DISK" ] || {
  echo "run-vm.sh: --disk FILE is required for start" >&2
  exit 2
}
[ -f "$DISK" ] || {
  echo "run-vm.sh: disk not found: $DISK" >&2
  exit 1
}
[ -z "$SEED_ISO" ] || [ -f "$SEED_ISO" ] || {
  echo "run-vm.sh: seed ISO not found: $SEED_ISO" >&2
  exit 1
}
[ -x "$KRUNKIT" ] || {
  echo "run-vm.sh: krunkit not executable: $KRUNKIT (build it with tools/krunkit/build-libkrun.sh)" >&2
  exit 1
}
GVPROXY_BIN="$(command -v "$GVPROXY" 2>/dev/null || true)"
[ -n "$GVPROXY_BIN" ] && [ -x "$GVPROXY_BIN" ] || {
  echo "run-vm.sh: gvproxy not found or not executable: $GVPROXY" >&2
  exit 1
}

mkdir -p "$STATE"
STATE="$(cd "$STATE" && pwd)"
DISK="$(cd "$(dirname "$DISK")" && pwd)/$(basename "$DISK")"
[ -z "$SEED_ISO" ] || SEED_ISO="$(cd "$(dirname "$SEED_ISO")" && pwd)/$(basename "$SEED_ISO")"

if pid_alive "$STATE/krunkit.pid"; then
  echo "run-vm.sh: VM already running in $STATE (pid $(cat "$STATE/krunkit.pid"))" >&2
  exit 1
fi
stop_pid "$STATE/gvproxy.pid"
rm -f "$STATE/gv.sock" "$STATE/gvapi.sock" "$STATE/rest.sock" "$STATE/krunkit.pid" "$STATE/gvproxy.pid"

if [ -z "$MAC" ]; then
  if [ -f "$STATE/mac" ]; then
    MAC="$(cat "$STATE/mac")"
  else
    MAC="$(python3 -c 'import secrets; b=secrets.token_bytes(5); print("52:" + ":".join(f"{x:02x}" for x in b))')"
    printf '%s\n' "$MAC" >"$STATE/mac"
  fi
else
  printf '%s\n' "$MAC" >"$STATE/mac"
fi
printf '%s\n' "$SSH_PORT" >"$STATE/ssh_port"

: >"$STATE/console.log"
: >"$STATE/krunkit.log"
: >"$STATE/gvproxy.log"

nohup "$GVPROXY_BIN" \
  -listen-vfkit "unixgram://$STATE/gv.sock" \
  -listen "unix://$STATE/gvapi.sock" \
  -ssh-port -1 \
  -log-file "$STATE/gvproxy.log" \
  -pid-file "$STATE/gvproxy.pid" \
  </dev/null >/dev/null 2>&1 &

GV_READY=0
for _ in $(seq 1 100); do
  if [ -S "$STATE/gv.sock" ] && [ -S "$STATE/gvapi.sock" ]; then
    GV_READY=1
    break
  fi
  sleep 0.1
done
if [ "$GV_READY" != 1 ]; then
  stop_pid "$STATE/gvproxy.pid"
  echo "run-vm.sh: gvproxy failed to create sockets (see $STATE/gvproxy.log)" >&2
  exit 1
fi

KR_ARGS=(
  --cpus "$CPUS"
  --memory "$MEMORY"
  --bootloader "efi,variable-store=$STATE/efi-vars,create"
  --device "virtio-blk,path=$DISK,format=raw"
  --device "virtio-net,type=unixgram,path=$STATE/gv.sock,mac=$MAC,offloading=on,vfkitMagic=on"
  --device "virtio-serial,logFilePath=$STATE/console.log"
  --device "virtio-gpu,width=$WIDTH,height=$HEIGHT"
  --krun-log-level "$KRUN_LOG_LEVEL"
  --restful-uri "unix://$STATE/rest.sock"
  --pidfile "$STATE/krunkit.pid"
  --log-file "$STATE/krunkit.log"
)
[ -z "$SEED_ISO" ] || KR_ARGS+=(--device "virtio-blk,path=$SEED_ISO,format=raw")
[ -z "$FIRMWARE" ] || KR_ARGS+=(--firmware-path "$FIRMWARE")

nohup "$KRUNKIT" "${KR_ARGS[@]}" </dev/null >>"$STATE/krunkit-stdio.log" 2>&1 &
KR_PID=$!
printf '%s\n' "$KR_PID" >"$STATE/krunkit.pid"

api() { curl -s --fail-with-body --unix-socket "$STATE/gvapi.sock" "http://gv$1" "${@:2}"; }

IP=""
for _ in $(seq 1 "$TIMEOUT"); do
  if ! kill -0 "$KR_PID" 2>/dev/null; then
    stop_pid "$STATE/gvproxy.pid"
    echo "run-vm.sh: krunkit exited early (see $STATE/krunkit.log and $STATE/krunkit-stdio.log)" >&2
    exit 1
  fi
  IP="$(api /services/dhcp/leases 2>/dev/null | python3 -c 'import json,sys; m=sys.argv[1].lower(); print(next((k for k,v in json.load(sys.stdin).items() if v.lower()==m), ""))' "$MAC" 2>/dev/null || true)"
  [ -n "$IP" ] && break
  sleep 1
done

if [ -z "$IP" ]; then
  stop_pid "$STATE/krunkit.pid"
  stop_pid "$STATE/gvproxy.pid"
  echo "run-vm.sh: guest did not acquire a gvproxy DHCP lease for MAC $MAC within ${TIMEOUT}s (see $STATE/console.log)" >&2
  exit 1
fi

if ! WHY="$(api /services/forwarder/expose -X POST -d "{\"local\":\"127.0.0.1:${SSH_PORT}\",\"remote\":\"${IP}:22\"}" 2>&1)"; then
  stop_pid "$STATE/krunkit.pid"
  stop_pid "$STATE/gvproxy.pid"
  echo "run-vm.sh: gvproxy failed to forward 127.0.0.1:${SSH_PORT} -> ${IP}:22: ${WHY}" >&2
  exit 1
fi

echo "started state=${STATE} krunkit=${KR_PID} mac=${MAC} ip=${IP} ssh=127.0.0.1:${SSH_PORT}"
