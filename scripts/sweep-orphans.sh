#!/bin/bash
# Clean up CI resources left behind by cancelled or timed-out builds in the
# build region. Dry run unless --apply.
#
#   scripts/sweep-orphans.sh [--apply] [--max-age-hours N] [--region R]
#
# Only touches resources CI creates: instances tagged gitsnap:builder or
# gitsnap:smoke, unfinished AMIs (tagged gitsnap:builder but never
# gitsnap:managed) and their snapshots, packer_* key pairs, and security groups
# tagged gitsnap:builder. Everything must be older than --max-age-hours
# (default 3) so running builds are never hit.
set -euo pipefail

apply=false
max_age_hours=3
region="${AWS_REGION:-us-east-1}"
while [ $# -gt 0 ]; do
    case "$1" in
        --apply) apply=true ;;
        --max-age-hours) max_age_hours="$2"; shift ;;
        --region) region="$2"; shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done

cutoff=$(date -u -d "-${max_age_hours} hours" +%Y-%m-%dT%H:%M:%S 2>/dev/null ||
    date -u -v-"${max_age_hours}"H +%Y-%m-%dT%H:%M:%S)
run() { echo "+ $*"; ${apply} && "$@"; return 0; }

# --- Instances ------------------------------------------------------------------
for key in gitsnap:builder gitsnap:smoke; do
    ids=$(aws ec2 describe-instances --region "${region}" \
        --filters "Name=tag-key,Values=${key}" Name=instance-state-name,Values=pending,running,stopping,stopped \
        --query "Reservations[].Instances[?LaunchTime<'${cutoff}'].InstanceId" --output text)
    for id in ${ids}; do
        run aws ec2 terminate-instances --region "${region}" --instance-ids "${id}"
    done
done

# --- Unfinished AMIs ----------------------------------------------------------------
# A build that fails after CreateImage can leave an AMI that only has Packer's
# launch tags. Finished AMIs always carry gitsnap:managed and are left alone.
unfinished=$(aws ec2 describe-images --region "${region}" --owners self \
    --filters Name=tag-key,Values=gitsnap:builder --query Images --output json |
    jq -c --arg cutoff "${cutoff}" '.[]
        | select([.Tags[]?.Key] | index("gitsnap:managed") | not)
        | select(.CreationDate < $cutoff)
        | {id: .ImageId, name: .Name, snapshots: [.BlockDeviceMappings[].Ebs.SnapshotId // empty]}')
while read -r img; do
    [ -n "${img}" ] || continue
    echo "unfinished AMI $(jq -r .name <<<"${img}")"
    run aws ec2 deregister-image --region "${region}" --image-id "$(jq -r .id <<<"${img}")"
    for snap in $(jq -r '.snapshots[]' <<<"${img}"); do
        run aws ec2 delete-snapshot --region "${region}" --snapshot-id "${snap}"
    done
done <<<"${unfinished}"

# --- Packer key pairs -------------------------------------------------------------
keys=$(aws ec2 describe-key-pairs --region "${region}" --filters 'Name=key-name,Values=packer_*' \
    --query "KeyPairs[?CreateTime<'${cutoff}'].KeyName" --output text)
for k in ${keys}; do
    run aws ec2 delete-key-pair --region "${region}" --key-name "${k}"
done

# --- Packer security groups (deletion fails harmlessly while still in use) ------
sgs=$(aws ec2 describe-security-groups --region "${region}" --filters Name=tag-key,Values=gitsnap:builder \
    --query 'SecurityGroups[].GroupId' --output text)
for sg in ${sgs}; do
    in_use=$(aws ec2 describe-network-interfaces --region "${region}" --filters "Name=group-id,Values=${sg}" \
        --query 'length(NetworkInterfaces)' --output text)
    [ "${in_use}" = "0" ] || continue
    if ${apply}; then
        echo "+ aws ec2 delete-security-group --group-id ${sg}"
        aws ec2 delete-security-group --region "${region}" --group-id "${sg}" || echo "  (skipped: ${sg} still referenced)"
    else
        echo "+ aws ec2 delete-security-group --group-id ${sg}"
    fi
done

${apply} || echo "dry run; pass --apply to delete"
