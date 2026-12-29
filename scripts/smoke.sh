#!/bin/bash
# Boot-test a freshly built (private) AMI with two throwaway instances, both
# launched WITHOUT a key pair:
#
#   audit   tests/smoke-userdata.sh: leftover audit, identity regeneration,
#           runner copy-and-run.
#   compat  Sprintr's real user_data.sh rendered by render-userdata.sh, run by
#           cloud-init exactly as in production up to runner registration.
#
#   scripts/smoke.sh <ami-id> <x86_64|arm64> [region] [packer-build-log]
#
# COMPAT_MODE=warn reports a compat failure without failing the smoke test.
# With a Packer log, host keys and machine-id on first boot must differ from
# the ones recorded at build time.
set -euo pipefail

ami="${1:?ami id}"
arch="${2:?arch}"
region="${3:-us-east-1}"
build_log="${4:-}"
compat_mode="${COMPAT_MODE:-enforce}"
timeout_secs="${SMOKE_TIMEOUT:-1200}"
repo="$(cd "$(dirname "$0")/.." && pwd)"

case "${arch}" in
    x86_64) itype=t3.small ;;
    arm64) itype=t4g.small ;;
    *) echo "unsupported arch ${arch}" >&2; exit 2 ;;
esac

work="$(mktemp -d)"
instances=()
# shellcheck disable=SC2329 # invoked via trap
cleanup() {
    [ "${#instances[@]}" -gt 0 ] &&
        aws ec2 terminate-instances --region "${region}" --instance-ids "${instances[@]}" >/dev/null || true
    rm -rf "${work}"
}
trap cleanup EXIT

cp "${repo}/tests/smoke-userdata.sh" "${work}/audit.sh"
"${repo}/scripts/render-userdata.sh" >"${work}/compat.sh"

subnet_args=()
[ -n "${SUBNET_ID:-}" ] && subnet_args=(--subnet-id "${SUBNET_ID}")

launch() { # <role> <userdata-file>
    aws ec2 run-instances --region "${region}" \
        --image-id "${ami}" --instance-type "${itype}" "${subnet_args[@]}" \
        --user-data "file://$2" \
        --metadata-options HttpTokens=required,HttpEndpoint=enabled \
        --instance-initiated-shutdown-behavior terminate \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=sprintr-ami-smoke-$1-${ami}},{Key=sprintr:smoke,Value=true}]" \
        --query 'Instances[0].InstanceId' --output text
}

audit_id=$(launch audit "${work}/audit.sh")
instances+=("${audit_id}")
compat_id=$(launch compat "${work}/compat.sh")
instances+=("${compat_id}")
echo "launched audit=${audit_id} compat=${compat_id} (${itype}) from ${ami}"

console_of() {
    aws ec2 get-console-output --region "${region}" --instance-id "$1" --latest \
        --query Output --output text 2>/dev/null | tr -d '\r' || true
}

audit_console=""
compat_console=""
deadline=$((SECONDS + timeout_secs))
while [ "${SECONDS}" -lt "${deadline}" ]; do
    grep -qE 'SPRINTR_SMOKE_(OK|FAILED)' <<<"${audit_console}" || audit_console=$(console_of "${audit_id}")
    grep -q 'SPRINTR_USERDATA_EXIT' <<<"${compat_console}" || compat_console=$(console_of "${compat_id}")
    if grep -qE 'SPRINTR_SMOKE_(OK|FAILED)' <<<"${audit_console}" &&
        grep -q 'SPRINTR_USERDATA_EXIT' <<<"${compat_console}"; then
        break
    fi
    sleep 20
done

failures=0

# --- audit instance ------------------------------------------------------------
echo "== audit"
grep -E 'SPRINTR_(SMOKE|BOOT)' <<<"${audit_console}" || true
if ! grep -q 'SPRINTR_SMOKE_OK' <<<"${audit_console}"; then
    echo "audit instance did not report SPRINTR_SMOKE_OK" >&2
    failures=$((failures + 1))
fi

if [ -n "${build_log}" ]; then
    build_keys=$(grep -oE 'SPRINTR_BUILD_HOSTKEY [^ ]+' "${build_log}" | awk '{print $2}' | sort -u)
    boot_keys=$(grep -oE 'SPRINTR_BOOT_HOSTKEY [^ ]+' <<<"${audit_console}" | awk '{print $2}' | sort -u)
    build_mid=$(grep -oE 'SPRINTR_BUILD_MACHINE_ID [0-9a-f]+' "${build_log}" | awk '{print $2}' | tail -n1)
    boot_mid=$(grep -oE 'SPRINTR_BOOT_MACHINE_ID [0-9a-f]+' <<<"${audit_console}" | awk '{print $2}' | tail -n1)

    if [ -z "${build_keys}" ] || [ -z "${boot_keys}" ]; then
        echo "could not read host key fingerprints from build log and console" >&2
        failures=$((failures + 1))
    elif [ -n "$(comm -12 <(echo "${build_keys}") <(echo "${boot_keys}"))" ]; then
        echo "host keys were NOT regenerated on first boot" >&2
        failures=$((failures + 1))
    else
        echo "host keys regenerated"
    fi
    if [ -z "${boot_mid}" ] || [ "${boot_mid}" = "${build_mid}" ]; then
        echo "machine-id was NOT regenerated on first boot" >&2
        failures=$((failures + 1))
    else
        echo "machine-id regenerated"
    fi
fi

# --- compat instance (Sprintr's real user data) ---------------------------------
echo "== compat ($(cat "${repo}/sprintr-ref.txt"))"
grep -E 'SPRINTR_USERDATA' <<<"${compat_console}" || true
if grep -q 'SPRINTR_USERDATA_OK' <<<"${compat_console}" &&
    grep -q 'SPRINTR_USERDATA_EXIT rc=0 ' <<<"${compat_console}"; then
    echo "Sprintr user data completed every step up to RunnerConfig"
else
    echo "Sprintr user data did not complete; last console lines:" >&2
    tail -n 30 <<<"${compat_console}" >&2
    if [ "${compat_mode}" = "enforce" ]; then
        failures=$((failures + 1))
    else
        echo "COMPAT_MODE=${compat_mode}: not failing the smoke test" >&2
    fi
fi

[ "${failures}" -eq 0 ] && echo "smoke test passed for ${ami}"
exit "${failures}"
