#!/bin/bash
# In-image assertions. Any failure fails the Packer build, so a broken image
# never reaches the AMI step.
#
# Sprintr compatibility is NOT judged here: the smoke test runs Sprintr's real
# rendered user_data.sh on an instance booted from the finished AMI.
#
# SIMULATE=1 (scripts/simulate.sh) skips the login checks: slim container
# images lack passwd/sshd, which every EC2 image has.
set -uo pipefail

: "${RUNNER_VERSION:?}" "${BUILD_USER:?}"
SIMULATE="${SIMULATE:-0}"

failures=0
fail() { echo "VALIDATE FAIL: $*" >&2; failures=$((failures + 1)); }
warn() { echo "VALIDATE WARN: $*" >&2; }
pass() { echo "VALIDATE OK:   $*"; }

# --- Native libraries the runner (.NET) needs ---------------------------------
# Capture once: `ldconfig -p | grep -q` races SIGPIPE under pipefail.
libs=$(ldconfig -p)
for lib in libicuuc libssl libkrb5 libz; do
    if grep -q "${lib}\.so" <<<"${libs}"; then pass "library ${lib}"; else fail "library ${lib} missing"; fi
done
if grep -q 'liblttng-ust\.so' <<<"${libs}"; then pass "library liblttng-ust"; else warn "liblttng-ust missing (optional)"; fi

# --- Runner binary ------------------------------------------------------------
listener=/opt/actions-runner/current/bin/Runner.Listener
if [ -x "${listener}" ]; then
    got=$(RUNNER_ALLOW_RUNASROOT=1 "${listener}" --version 2>/dev/null | tr -d '\r' | tail -n1)
    if [ "${got}" = "${RUNNER_VERSION}" ]; then pass "runner ${got}"; else fail "runner reports '${got}', want ${RUNNER_VERSION}"; fi
else
    fail "${listener} not found"
fi
# Running the listener may create _diag; keep the bake pristine.
rm -rf /opt/actions-runner/current/_diag
for f in .credentials .credentials_rsaparams .runner .env .path; do
    [ -e "/opt/actions-runner/current/${f}" ] && fail "runner config file ${f} present in image"
done

# Sprintr's user data runs `useradd -m runner` under set -e.
if id runner >/dev/null 2>&1; then fail "user 'runner' exists; Sprintr's useradd would fail"; else pass "no 'runner' user"; fi

# --- Login hardening (checked here because sshd -T needs host keys) ---------
if [ "${SIMULATE}" = "1" ]; then
    warn "SIMULATE=1: skipping passwd/sshd checks"
else
    for u in root "${BUILD_USER}"; do
        status=$(passwd -S "${u}" 2>/dev/null | awk '{print $2}')
        case "${status}" in
            "") fail "could not read password status for ${u}" ;;
            P | PS | NP) fail "account ${u} has a usable or empty password (passwd -S: ${status})" ;;
            *) pass "account ${u} password locked (${status})" ;;
        esac
    done
    sshd_cfg=$(/usr/sbin/sshd -T 2>/dev/null)
    grep -qx 'passwordauthentication yes' <<<"${sshd_cfg}" && fail "sshd allows password authentication"
    grep -qx 'permitrootlogin yes' <<<"${sshd_cfg}" && fail "sshd permits root login with password"
    if [ -n "${sshd_cfg}" ]; then pass "sshd config checked"; else fail "could not read sshd config (sshd -T)"; fi
fi

if [ "${failures}" -gt 0 ]; then
    echo "${failures} validation check(s) failed" >&2
    exit 1
fi
