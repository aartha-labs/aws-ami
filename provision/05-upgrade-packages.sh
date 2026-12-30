#!/bin/bash
# Apply every available package update, security fixes included, on top of the
# base AMI. Images are never patched in place: rebuild to pick up new fixes.
# Runs before anything is installed so later steps see the upgraded system.
set -euo pipefail

: "${OS_ID:?}"

if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    # needrestart would otherwise restart services (sshd included) mid-build.
    export NEEDRESTART_SUSPEND=1
    apt_opts=(-y -o DPkg::Lock::Timeout=300
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
    apt-get "${apt_opts[@]}" update
    # full-upgrade, not upgrade: kernel fixes arrive as new packages, which
    # upgrade holds back.
    apt-get "${apt_opts[@]}" full-upgrade
elif command -v dnf >/dev/null 2>&1; then
    if [ "${OS_ID}" = al2023 ]; then
        # AL2023 pins repos to the AMI's release; latest moves to the newest
        # release, which is where security fixes land.
        dnf -y upgrade --refresh --releasever=latest
    else
        dnf -y upgrade --refresh
    fi
else
    echo "error: no supported package manager (apt-get or dnf)" >&2
    exit 1
fi
