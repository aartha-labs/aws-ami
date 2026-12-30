#!/bin/bash
# Print the next free "<YYYYMMDD>-<n>" for an AMI name
# sprintr-runner-<os_id>-<os_version>-<arch>-<YYYYMMDD>-<n>.
#
#   scripts/next-ami-version.sh <os_id> <os_version> <arch>
#
# n is one more than the highest n already used today (UTC) in any region in
# regions.txt: promoted copies share the source's name and AMI names must be
# unique per region. Using the maximum rather than a count means deregistered
# gaps are never reused. A region that refuses the lookup is skipped with a
# warning; the build region (AWS_REGION, default us-east-1) must succeed.
set -euo pipefail

os_id="${1:?os_id}"
os_version="${2:?os_version}"
arch="${3:?arch}"
build_region="${AWS_REGION:-us-east-1}"
repo="$(cd "$(dirname "$0")/.." && pwd)"

date_part="${AMI_DATE:-$(date -u +%Y%m%d)}"
prefix="sprintr-runner-${os_id}-${os_version}-${arch}-${date_part}-"

# Highest numeric suffix among names read from stdin; 0 when there are none.
max_suffix() {
    local p="$1"
    awk -v p="${p}" 'index($0, p) == 1 { s = substr($0, length(p) + 1); if (s ~ /^[0-9]+$/ && s + 0 > m) m = s + 0 } END { print m + 0 }'
}

regions=$(grep -vE '^\s*(#|$)' "${repo}/regions.txt")
max=0
for r in ${regions}; do
    if ! names=$(aws ec2 describe-images --region "${r}" --owners self \
        --filters "Name=name,Values=${prefix}*" --query 'Images[].Name' --output text 2>/dev/null); then
        if [ "${r}" = "${build_region}" ]; then
            echo "error: could not list AMIs in build region ${r}" >&2
            exit 1
        fi
        echo "warning: could not list AMIs in ${r}; skipping it" >&2
        continue
    fi
    n=$(tr '\t' '\n' <<<"${names}" | max_suffix "${prefix}")
    [ "${n}" -gt "${max}" ] && max="${n}"
done

echo "${date_part}-$((max + 1))"
