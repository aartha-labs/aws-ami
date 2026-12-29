#!/bin/bash
# Stop background package jobs from racing Sprintr's boot-time installs.
# Ephemeral runners get patched by the weekly rebuild, not in place.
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
