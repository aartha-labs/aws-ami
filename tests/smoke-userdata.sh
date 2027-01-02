#!/bin/bash
# Smoke test for a freshly built AMI. scripts/smoke.sh passes this file as EC2
# user data to an instance launched WITHOUT a key pair.
# Results go to the serial console, which CI reads with
# `aws ec2 get-console-output`.
set -uo pipefail

failures=0

out() { echo "$*" | tee /dev/console; }
check() {
    local name="$1"
    shift
    if "$@"; then out "GITSNAP_SMOKE PASS ${name}"; else out "GITSNAP_SMOKE FAIL ${name}"; failures=$((failures + 1)); fi
}

boot_epoch=$(($(date +%s) - $(cut -d. -f1 /proc/uptime)))

# --- Identities must be regenerated (CI compares with the build's values) ---
for k in /etc/ssh/ssh_host_*_key.pub; do
    [ -e "${k}" ] && out "GITSNAP_BOOT_HOSTKEY $(ssh-keygen -lf "${k}" | awk '{print $2}')"
done
out "GITSNAP_BOOT_MACHINE_ID $(cat /etc/machine-id)"

# --- Leftover audit on the real artifact ---------------------------------------
no_authorized_keys() {
    # Launched without a key pair, so cloud-init has nothing to inject.
    [ -z "$(find / -xdev \( -name authorized_keys -o -name authorized_keys2 \) -size +0 2>/dev/null)" ]
}
host_keys_present() { compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; }
machine_id_present() { [ -s /etc/machine-id ]; }
no_stale_tmp() {
    # Anything in tmp older than this boot came from the build. Allow 2 minutes
    # of slack: boot_epoch is rounded to whole seconds and chrony may step the
    # clock early in boot, while real build leftovers are older by at least
    # the time it takes to create the AMI.
    local stale
    stale=$(find /tmp /var/tmp -mindepth 1 ! -newermt "@$((boot_epoch - 120))" 2>/dev/null)
    [ -z "${stale}" ] && return 0
    while read -r f; do out "GITSNAP_SMOKE STALE ${f}"; done <<<"${stale}"
    return 1
}
single_boot_journal() {
    # Every journal entry must come from this boot; any other boot ID means the
    # build's journal survived. Not --list-boots (gained a header in systemd
    # 252) and not -b -1 (ignored, exit 0, when the journal is volatile).
    local current others
    current=$(tr -d - </proc/sys/kernel/random/boot_id)
    others=$(journalctl -F _BOOT_ID 2>/dev/null | grep -vx "${current}")
    [ -z "${others}" ]
}
single_cloud_init_run() { [ "$(grep -c "running 'init-local'" /var/log/cloud-init.log 2>/dev/null)" -le 1 ]; }
manifest_present() { grep -q '"schema": 1' /etc/gitsnap/ami-manifest.json; }

check no-authorized-keys no_authorized_keys
check host-keys-regenerated host_keys_present
check machine-id-regenerated machine_id_present
check no-stale-tmp no_stale_tmp
check single-boot-journal single_boot_journal
check single-cloud-init-run single_cloud_init_run
check ami-manifest manifest_present

# --- Runner copied to a fresh user's home and run unprivileged ---------------
runner_flow() {
    useradd -m -s /bin/bash runner &&
        sudo -u runner mkdir /home/runner/runner &&
        cp -a /opt/actions-runner/current/. /home/runner/runner/ &&
        chown -R runner /home/runner/runner &&
        [ "$(sudo -u runner /home/runner/runner/bin/Runner.Listener --version | tr -d '\r' | tail -n1)" \
            = "$(sed -n 's/.*"runner_version": "\(.*\)".*/\1/p' /etc/gitsnap/ami-manifest.json)" ]
}
check runner-flow runner_flow

out "GITSNAP_SMOKE_SECONDS_SINCE_BOOT $(cut -d. -f1 /proc/uptime)"
if [ "${failures}" -eq 0 ]; then
    out "GITSNAP_SMOKE_OK"
else
    out "GITSNAP_SMOKE_FAILED ${failures}"
fi
