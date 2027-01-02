#!/bin/bash
# Wait for first-boot work on the build instance to settle before touching
# the package manager.
set -euo pipefail

if command -v cloud-init >/dev/null 2>&1; then
    cloud-init status --wait || {
        # Exit code 2 means "done with recoverable errors", which stock
        # images sometimes report; anything else is fatal.
        rc=$?
        [ "$rc" -eq 2 ] || exit "$rc"
    }
fi

if [ -e /var/lib/dpkg ]; then
    for _ in $(seq 1 60); do
        if ! fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; then
            exit 0
        fi
        echo "waiting for dpkg/apt lock ..."
        sleep 5
    done
    echo "error: dpkg/apt lock still held after 5 minutes" >&2
    exit 1
fi
