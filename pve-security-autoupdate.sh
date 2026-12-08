#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Coded
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#
# pve-security-autoupdate.sh
#
# Sets up nightly unattended upgrades on a Proxmox VE host, restricted to the
# Debian security origin. Proxmox-shipped packages (kernel, QEMU, corosync,
# Ceph, pve-*) are NOT touched and still need a manual "apt dist-upgrade".
# Nothing reboots automatically.
#
# Usage:
#   ./pve-security-autoupdate.sh [-t HH:MM] [-m MAILTO] [-f]
#
#   -t HH:MM   Run the nightly upgrade at this time (default: Debian's 06:00).
#              Give each node in a cluster a different time to stagger them.
#   -m MAILTO  Where error reports are mailed (default: root).
#   -f         Run even if this host does not look like Proxmox VE.
#
# Safe to run more than once: it overwrites only the files it created.

set -euo pipefail

RUN_TIME=""
MAILTO="root"
FORCE=0

CONF_ORIGINS="/etc/apt/apt.conf.d/51pve-security-only"
CONF_PERIODIC="/etc/apt/apt.conf.d/20auto-upgrades"
TIMER_DIR="/etc/systemd/system/apt-daily-upgrade.timer.d"
TIMER_OVERRIDE="${TIMER_DIR}/override.conf"

usage() {
    # Inline text, not read from $0, so it also works with "curl ... | bash".
    cat <<'EOF'
Usage: pve-security-autoupdate.sh [-t HH:MM] [-m MAILTO] [-f]

  -t HH:MM   Run the nightly upgrade at this time (default: Debian's 06:00).
             Give each node in a cluster a different time to stagger them.
  -m MAILTO  Where error reports are mailed (default: root).
  -f         Run even if this host does not look like Proxmox VE.
EOF
    exit "${1:-0}"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

while getopts ":t:m:fh" opt; do
    case "$opt" in
        t) RUN_TIME="$OPTARG" ;;
        m) MAILTO="$OPTARG" ;;
        f) FORCE=1 ;;
        h) usage 0 ;;
        :) die "option -$OPTARG needs a value" ;;
        *) usage 1 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "run this as root"

if [ -n "$RUN_TIME" ] && ! [[ "$RUN_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    die "-t must be HH:MM in 24-hour format, got '$RUN_TIME'"
fi

if ! [[ "$MAILTO" =~ ^[A-Za-z0-9._%+@-]+$ ]]; then
    die "-m contains unexpected characters: '$MAILTO'"
fi

if ! command -v pveversion >/dev/null 2>&1 && [ "$FORCE" -ne 1 ]; then
    die "this host does not look like Proxmox VE (no pveversion). Use -f to run anyway."
fi

echo "==> Installing unattended-upgrades"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq unattended-upgrades apt-listchanges

echo "==> Writing ${CONF_ORIGINS}"
# Quoted heredoc: ${distro_codename} must reach apt literally.
cat > "$CONF_ORIGINS" <<'EOF'
// Managed by pve-security-autoupdate.sh
// Only Debian security updates. Proxmox packages (origin "Proxmox") never match.
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::MailReport "only-on-error";
EOF
echo "Unattended-Upgrade::Mail \"${MAILTO}\";" >> "$CONF_ORIGINS"

echo "==> Writing ${CONF_PERIODIC}"
cat > "$CONF_PERIODIC" <<'EOF'
// Managed by pve-security-autoupdate.sh
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

if [ -n "$RUN_TIME" ]; then
    echo "==> Scheduling the nightly upgrade at ${RUN_TIME}"
    mkdir -p "$TIMER_DIR"
    cat > "$TIMER_OVERRIDE" <<EOF
# Managed by pve-security-autoupdate.sh
[Timer]
OnCalendar=
OnCalendar=*-*-* ${RUN_TIME}
RandomizedDelaySec=15m
EOF
    systemctl daemon-reload
fi

echo "==> Enabling apt timers"
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null
systemctl restart apt-daily-upgrade.timer

echo "==> Dry run"
DRY_LOG="$(mktemp)"
trap 'rm -f "$DRY_LOG"' EXIT
if ! unattended-upgrade --dry-run --debug >"$DRY_LOG" 2>&1; then
    cat "$DRY_LOG"
    die "the dry run failed, see the output above"
fi

grep -E '^Allowed origins are:' "$DRY_LOG" || true
PKG_LINE="$(grep -E '^Packages that will be upgraded:' "$DRY_LOG" || true)"
echo "${PKG_LINE:-No packages to upgrade right now.}"

if grep -E '^Allowed origins are:' "$DRY_LOG" | grep -qi 'proxmox'; then
    die "a Proxmox origin is allowed; check other files in /etc/apt/apt.conf.d/"
fi

if echo "$PKG_LINE" | grep -Eq '(^|[ :])(pve-|proxmox-|corosync|ceph|qemu-server|libpve)'; then
    die "Proxmox packages are in the upgrade list; check /etc/apt/apt.conf.d/"
fi

echo
echo "==> Done. Next scheduled runs:"
systemctl list-timers 'apt-daily*' --no-pager || true
echo
echo "Logs: /var/log/unattended-upgrades/"
echo "Reminder: Proxmox packages still need a manual 'apt dist-upgrade', and"
echo "kernel or library fixes need a reboot or service restart to take effect."
