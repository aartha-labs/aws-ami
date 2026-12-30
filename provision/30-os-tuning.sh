#!/bin/bash
# Stop background package jobs from racing boot-time installs, and make sure
# the kernel logs to the serial console EC2 captures.
# Ephemeral runners get patched by rebuilding the image, not in place.
set -euo pipefail

if command -v apt-get >/dev/null 2>&1; then
    systemctl disable --now apt-daily.timer apt-daily-upgrade.timer || true
    systemctl mask apt-daily.service apt-daily-upgrade.service unattended-upgrades.service || true
    cat > /etc/apt/apt.conf.d/99-sprintr-no-periodic <<'CONF'
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
CONF
fi

if systemctl list-unit-files dnf-makecache.timer >/dev/null 2>&1; then
    systemctl disable --now dnf-makecache.timer || true
fi

# CentOS Stream 9 aarch64 boots without a serial console, so EC2's console
# output (and the smoke test, which reads it) gets nothing. Containers in
# simulate have no boot entries, so they skip this.
if command -v grubby >/dev/null 2>&1 && [ -d /boot/loader/entries ] &&
    ! grep -q 'console=ttyS0' /proc/cmdline; then
    grubby --update-kernel=ALL --args="console=tty0 console=ttyS0,115200n8 earlycon"
fi
