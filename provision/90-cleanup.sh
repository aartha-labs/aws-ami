#!/bin/bash
# Generalize the image for public sharing, then prove nothing is left behind.
# MUST be the last provisioner: it deletes the SSH key Packer logs in with.
#
# This is the second line of defense. The first is that no secret ever enters
# the build instance (no instance profile, no EC2 user data, no tokens), because
# deleted blocks can survive on a public snapshot.
set -uo pipefail

: "${BUILD_USER:?}"

# Record identities before deleting them so the smoke test can prove they
# were regenerated on first boot. Public key fingerprints and machine-id are
# not secret.
for k in /etc/ssh/ssh_host_*_key.pub; do
    [ -e "${k}" ] && echo "SPRINTR_BUILD_HOSTKEY $(ssh-keygen -lf "${k}" | awk '{print $2}')"
done
echo "SPRINTR_BUILD_MACHINE_ID $(cat /etc/machine-id 2>/dev/null)"

# --- Package caches -----------------------------------------------------------
if command -v apt-get >/dev/null 2>&1; then
    apt-get -y autoremove --purge
    apt-get clean
    rm -rf /var/lib/apt/lists/*
fi
if command -v dnf >/dev/null 2>&1; then
    dnf -y autoremove || true
    dnf clean all
    rm -rf /var/cache/dnf/*
fi

# --- cloud-init state (instance data, user data, instance-id, seed, logs) ---
cloud-init clean --logs --seed
rm -rf /var/lib/cloud/*

# --- Machine identity ---------------------------------------------------------
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id /var/lib/systemd/random-seed

# --- SSH ----------------------------------------------------------------------
rm -f /etc/ssh/ssh_host_*
find / -xdev \( -name authorized_keys -o -name authorized_keys2 \) -type f -print -delete

# --- Network leases from the build instance ---------------------------------
rm -f /var/lib/dhclient/* /var/lib/dhcp/* /var/lib/NetworkManager/*.lease* /run/systemd/netif/leases/* 2>/dev/null || true

# --- User leftovers -----------------------------------------------------------
for home in /root /home/*; do
    [ -d "${home}" ] || continue
    rm -rf "${home}"/.bash_history "${home}"/.lesshst "${home}"/.viminfo "${home}"/.wget-hsts \
        "${home}"/.cache "${home}"/.aws "${home}"/.config/gh "${home}"/.sudo_as_admin_successful
done
rm -rf /tmp/* /tmp/.[!.]* /var/tmp/* /var/tmp/.[!.]* 2>/dev/null || true

# --- Logs -----------------------------------------------------------------------
journalctl --rotate >/dev/null 2>&1 || true
journalctl --vacuum-time=1s >/dev/null 2>&1 || true
rm -rf /var/log/journal/*
find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]' -o -name '*.old' \) -delete
find /var/log -type f -exec truncate -s 0 {} +

# --- Free space -----------------------------------------------------------------
fstrim -av || true
sync

# =============================================================================
# Self-check: fail the build if anything sensitive survived.
# =============================================================================
failures=0
fail() { echo "CLEANUP FAIL: $*" >&2; failures=$((failures + 1)); }

leftovers=$(find / -xdev \( -name authorized_keys -o -name authorized_keys2 \
    -o -name 'id_rsa' -o -name 'id_ecdsa' -o -name 'id_ed25519' -o -name 'id_dsa' \
    -o -name .credentials -o -name .credentials_rsaparams -o -name .runner \
    -o -path '*/.aws/credentials' -o -path '*/.config/gh/hosts.yml' \) \
    -not -path '/usr/*' -not -path '/proc/*' 2>/dev/null)
[ -n "${leftovers}" ] && fail "sensitive files remain: ${leftovers}"

compgen -G '/etc/ssh/ssh_host_*' >/dev/null && fail "SSH host keys remain"
[ -s /etc/machine-id ] && fail "/etc/machine-id is not empty"
[ -e /var/lib/cloud/instance ] && fail "cloud-init instance state remains"

secret_re='AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{36}|ghs_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{80,}|-----BEGIN ([A-Z]+ )?PRIVATE KEY-----'
# /opt/actions-runner is skipped: it is the upstream release, sha256-verified
# against GitHub's digest in 20-install-runner.sh, and its bundled npm docs
# contain example private-key headers. Runner credential files there are still
# caught by the filename check above.
hits=$(find /root /home /etc /opt /var/lib /var/log /var/tmp /tmp -path /opt/actions-runner -prune \
    -o -type f -print0 2>/dev/null | xargs -0 -r grep -IlE "${secret_re}" 2>/dev/null)
[ -n "${hits}" ] && fail "secret-like content found in: ${hits}"

leftover_tmp=$(find /tmp /var/tmp -mindepth 1 -not -name 'script_*.sh' 2>/dev/null)
[ -n "${leftover_tmp}" ] && fail "files remain in tmp: ${leftover_tmp}"

if [ "${failures}" -gt 0 ]; then
    echo "${failures} cleanup check(s) failed" >&2
    exit 1
fi
echo "cleanup self-check passed"
