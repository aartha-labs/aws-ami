#!/bin/bash
# Copy a smoke-tested AMI to every region in regions.txt, tag it, make it
# public and schedule its deprecation.
#
#   scripts/promote.sh <ami-id> [source-region]
#
# Prints one JSON object per region on stdout (the job log records what was
# published; nothing else reads it).
set -euo pipefail

ami="${1:?ami id}"
src_region="${2:-us-east-1}"
deprecate_days="${DEPRECATE_DAYS:-180}"
repo="$(cd "$(dirname "$0")/.." && pwd)"

regions=$(grep -vE '^\s*(#|$)' "${repo}/regions.txt")

deprecate_at=$(date -u -d "+${deprecate_days} days" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
    date -u -v+"${deprecate_days}"d +%Y-%m-%dT%H:%M:%SZ)

src=$(aws ec2 describe-images --region "${src_region}" --image-ids "${ami}" --query 'Images[0]')
name=$(jq -r .Name <<<"${src}")
tags=$(jq -c '[.Tags[] | select(.Key | startswith("aws:") | not)]' <<<"${src}")
[ "$(jq -r '[.Tags[] | select(.Key=="gitsnap:managed")][0].Value' <<<"${src}")" = "true" ] || {
    echo "${ami} is not tagged gitsnap:managed=true; refusing to publish" >&2
    exit 1
}

# Packer leaves the description unset (it would need ec2:ModifyImageAttribute,
# which the build role lacks); set it here and carry it to every copy.
tag() { jq -r --arg k "$1" '[.Tags[] | select(.Key == $k)][0].Value // "unknown"' <<<"${src}"; }
description="GitSnap GitHub Actions runner $(tag gitsnap:runner-version) on $(tag gitsnap:os) $(tag gitsnap:os-version) ($(tag gitsnap:arch))"
aws ec2 modify-image-attribute --region "${src_region}" --image-id "${ami}" \
    --description "$(jq -nc --arg v "${description}" '{Value: $v}')"

# Public sharing fails silently-ish when the account blocks it; check first.
for r in ${regions}; do
    state=$(aws ec2 get-image-block-public-access-state --region "${r}" --query ImageBlockPublicAccessState --output text)
    if [ "${state}" != "unblocked" ]; then
        echo "image block public access is '${state}' in ${r}; run: aws ec2 disable-image-block-public-access --region ${r}" >&2
        exit 1
    fi
done

# Start every copy first so they run in parallel.
declare -A region_ami
for r in ${regions}; do
    if [ "${r}" = "${src_region}" ]; then
        region_ami[${r}]="${ami}"
        continue
    fi
    # AMI names are unique per region, so a copy left by an earlier failed
    # promote would make copy-image fail. Reuse it; the steps below are
    # idempotent and finish what that run started.
    existing=$(aws ec2 describe-images --region "${r}" --owners self \
        --filters "Name=name,Values=${name}" "Name=state,Values=pending,available" \
        --query 'Images[0].ImageId' --output text)
    if [ "${existing}" != "None" ] && [ -n "${existing}" ]; then
        region_ami[${r}]="${existing}"
        echo "reusing ${existing} in ${r} (copy of ${ami} from an earlier run)" >&2
    else
        region_ami[${r}]=$(aws ec2 copy-image --region "${r}" --source-region "${src_region}" \
            --source-image-id "${ami}" --name "${name}" --description "${description}" --copy-image-tags \
            --query ImageId --output text)
        echo "copying ${ami} -> ${region_ami[${r}]} in ${r}" >&2
    fi
done

for r in ${regions}; do
    id="${region_ami[${r}]}"
    # The waiter gives up after 10 minutes; large copies can take longer.
    for _ in 1 2 3 4 5 6; do
        aws ec2 wait image-available --region "${r}" --image-ids "${id}" && break
    done
    aws ec2 wait image-available --region "${r}" --image-ids "${id}"

    snapshots=$(aws ec2 describe-images --region "${r}" --image-ids "${id}" \
        --query 'Images[0].BlockDeviceMappings[].Ebs.SnapshotId' --output text)
    # Tag first: the publish role may only modify images tagged gitsnap:managed.
    # shellcheck disable=SC2086 # word splitting of snapshot ids is intended
    aws ec2 create-tags --region "${r}" --resources "${id}" ${snapshots} --tags "${tags}"

    # Packer leaves imds_support unset (the build role cannot modify image
    # attributes); require IMDSv2 on every published copy.
    if [ "$(aws ec2 describe-images --region "${r}" --image-ids "${id}" --query 'Images[0].ImdsSupport' --output text)" != "v2.0" ]; then
        aws ec2 modify-image-attribute --region "${r}" --image-id "${id}" --imds-support Value=v2.0
    fi
    aws ec2 modify-image-attribute --region "${r}" --image-id "${id}" \
        --launch-permission 'Add=[{Group=all}]'
    aws ec2 enable-image-deprecation --region "${r}" --image-id "${id}" \
        --deprecate-at "${deprecate_at}" >/dev/null

    jq -nc --arg region "${r}" --arg ami "${id}" --arg name "${name}" --argjson tags "${tags}" \
        '{region: $region, ami: $ami, name: $name} + ($tags | map({(.Key): .Value}) | add)'
    echo "published ${id} in ${r}" >&2
done
