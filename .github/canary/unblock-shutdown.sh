#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# GCE shutdown script of a canary VM (.github/workflows/canary.yml). The CI image's xnulinux-ci-agent.service powers the
# VM off when it cannot claim a runner job, which a canary VM never can, and that may happen before the startup script
# (vm-canary.sh) has stopped it. The first time this runs before vm-canary.sh has started, it removes the agent's unit,
# cancels the queued poweroff and starts the startup scripts. Any later shutdown (vm-canary.sh's own poweroff at the
# end, which sets the marker first) goes ahead.
set -uo pipefail

MARKER="/run/xnu-canary-unblocked"
if [ ! -f "$MARKER" ]; then
  touch "$MARKER"
  {
    echo "[canary-unblock] Disabling xnulinux-ci-agent.service and canceling queued poweroff..."
    rm -f /etc/systemd/system/xnulinux-ci-agent.service \
          /etc/systemd/system/multi-user.target.wants/xnulinux-ci-agent.service
    systemctl daemon-reload || true
    systemctl cancel || true
    systemctl reset-failed xnulinux.service || true
    systemctl start --no-block multi-user.target google-startup-scripts.service || true
    echo "[canary-unblock] Done; queued jobs:"
    systemctl list-jobs --no-pager || true
  } 2>&1 | tee /dev/console || true
fi
exit 0
