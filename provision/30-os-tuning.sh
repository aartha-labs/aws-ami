#!/bin/bash
# Stop background package jobs from racing boot-time installs, and make sure
# the kernel logs to the serial console EC2 captures.
# Ephemeral runners get patched by rebuilding the image, not in place.
set -euo pipefail

if command -v apt-get >/dev/null 2>&1; then
    systemctl disable --now apt-daily.timer apt-daily-upgrade.timer || true
    systemctl mask apt-daily.service apt-daily-upgrade.service unattended-upgrades.service || true
    cat > /etc/apt/apt.conf.d/99-gitsnap-no-periodic <<'CONF'
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
CONF
fi

if systemctl list-unit-files dnf-makecache.timer >/dev/null 2>&1; then
    systemctl disable --now dnf-makecache.timer || true
fi

# The last console= is /dev/console. CentOS Stream 9 aarch64 ships
# "console=ttyS0,115200n8 console=tty0", so /dev/console is the screen and
# EC2's console output (which the smoke test reads) stays empty. Make the
# serial port the only console there; grubby replaces existing console= args.
# Images already ending in console=ttyS0 are untouched, and containers in
# simulate have no boot entries, so they skip this.
last_console=$(grep -o 'console=[^ ]*' /proc/cmdline | tail -n1 || true)
if command -v grubby >/dev/null 2>&1 && [ -d /boot/loader/entries ] &&
    [[ "${last_console}" != console=ttyS0* ]]; then
    grubby --update-kernel=ALL --args="console=ttyS0,115200n8"
fi
