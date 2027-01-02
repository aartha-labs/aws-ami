#!/bin/bash
# Boot-test a freshly built (private) AMI with a throwaway instance launched
# WITHOUT a key pair, running tests/smoke-userdata.sh: leftover audit,
# identity regeneration, and the runner copied and run unprivileged.
#
#   scripts/smoke.sh <ami-id> <x86_64|arm64> [region] [packer-build-log]
#
# With a Packer log, host keys and machine-id on first boot must differ from
# the ones recorded at build time.
set -euo pipefail

ami="${1:?ami id}"
arch="${2:?arch}"
region="${3:-us-east-1}"
build_log="${4:-}"
timeout_secs="${SMOKE_TIMEOUT:-900}"
repo="$(cd "$(dirname "$0")/.." && pwd)"

case "${arch}" in
    x86_64) itype=t3.small ;;
    arm64) itype=t4g.small ;;
    *) echo "unsupported arch ${arch}" >&2; exit 2 ;;
esac

subnet_args=()
[ -n "${SUBNET_ID:-}" ] && subnet_args=(--subnet-id "${SUBNET_ID}")

iid=$(aws ec2 run-instances --region "${region}" \
    --image-id "${ami}" --instance-type "${itype}" "${subnet_args[@]}" \
    --user-data "file://${repo}/tests/smoke-userdata.sh" \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --instance-initiated-shutdown-behavior terminate \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=gitsnap-ami-smoke-${ami}},{Key=gitsnap:smoke,Value=true}]" \
    --query 'Instances[0].InstanceId' --output text)
echo "launched ${iid} (${itype}) from ${ami}"
# shellcheck disable=SC2329 # invoked via trap
cleanup() {
    aws ec2 terminate-instances --region "${region}" --instance-ids "${iid}" >/dev/null || true
}
trap cleanup EXIT

console=""
deadline=$((SECONDS + timeout_secs))
while [ "${SECONDS}" -lt "${deadline}" ]; do
    console=$(aws ec2 get-console-output --region "${region}" --instance-id "${iid}" --latest \
        --query Output --output text 2>/dev/null | tr -d '\r' || true)
    if grep -qE 'GITSNAP_SMOKE_(OK|FAILED)' <<<"${console}"; then
        break
    fi
    sleep 20
done

grep -E 'GITSNAP_(SMOKE|BOOT)' <<<"${console}" || true

failures=0
if ! grep -q 'GITSNAP_SMOKE_OK' <<<"${console}"; then
    echo "smoke test did not report GITSNAP_SMOKE_OK" >&2
    failures=$((failures + 1))
fi

if [ -n "${build_log}" ]; then
    build_keys=$(grep -oE 'GITSNAP_BUILD_HOSTKEY [^ ]+' "${build_log}" | awk '{print $2}' | sort -u)
    boot_keys=$(grep -oE 'GITSNAP_BOOT_HOSTKEY [^ ]+' <<<"${console}" | awk '{print $2}' | sort -u)
    build_mid=$(grep -oE 'GITSNAP_BUILD_MACHINE_ID [0-9a-f]+' "${build_log}" | awk '{print $2}' | tail -n1)
    boot_mid=$(grep -oE 'GITSNAP_BOOT_MACHINE_ID [0-9a-f]+' <<<"${console}" | awk '{print $2}' | tail -n1)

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

[ "${failures}" -eq 0 ] && echo "smoke test passed for ${ami}"
exit "${failures}"
