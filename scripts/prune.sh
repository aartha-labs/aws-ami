#!/bin/bash
# Keep the newest N Sprintr AMIs per (os, os-version, arch) in every region;
# deregister the rest and delete their snapshots. Dry run unless --apply.
#
#   scripts/prune.sh [--apply] [--keep N]
set -euo pipefail

apply=false
keep=3
while [ $# -gt 0 ]; do
    case "$1" in
        --apply) apply=true ;;
        --keep) keep="$2"; shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
repo="$(cd "$(dirname "$0")/.." && pwd)"

regions=$(grep -vE '^\s*(#|$)' "${repo}/regions.txt")
for r in ${regions}; do
    stale=$(aws ec2 describe-images --region "${r}" --owners self \
        --filters Name=tag:sprintr:managed,Values=true --query Images --output json |
        jq -c --argjson keep "${keep}" '
            map(. + {k: ([.Tags[] | select(.Key | IN("sprintr:os","sprintr:os-version","sprintr:arch")) | .Value] | sort | join("/"))})
            | group_by(.k)[]
            | sort_by(.CreationDate) | reverse | .[$keep:][]
            | {id: .ImageId, name: .Name, snapshots: [.BlockDeviceMappings[].Ebs.SnapshotId // empty]}')

    [ -z "${stale}" ] && { echo "${r}: nothing to prune"; continue; }

    while read -r img; do
        id=$(jq -r .id <<<"${img}")
        echo "${r}: prune $(jq -r .name <<<"${img}") (${id})"
        ${apply} || continue
        aws ec2 deregister-image --region "${r}" --image-id "${id}"
        for snap in $(jq -r '.snapshots[]' <<<"${img}"); do
            aws ec2 delete-snapshot --region "${r}" --snapshot-id "${snap}"
        done
    done <<<"${stale}"
done

${apply} || echo "dry run; pass --apply to deregister"
