#!/bin/bash
# Prune Sprintr AMIs in every region; deregister them and delete their
# snapshots. Dry run unless --apply.
#
#   scripts/prune.sh [--apply] [--keep N] [--grace-days D] [--private-hours H]
#
# Per (os, os-version, arch) and region:
#   - Public AMIs: the newest N (default 3) are kept. An older one is pruned only
#     once it has been out of the newest N for D days (default 30), so users who
#     pinned its id get a grace period after newer images replace it.
#   - Private AMIs (never published: failed smoke tests, unapproved promotes,
#     copies from a failed promote) are pruned after H hours (default 24). They
#     never count towards N, so failed builds cannot push a public AMI out.
set -euo pipefail

apply=false
keep=3
grace_days=30
private_hours=24
while [ $# -gt 0 ]; do
    case "$1" in
        --apply) apply=true ;;
        --keep) keep="$2"; shift ;;
        --grace-days) grace_days="$2"; shift ;;
        --private-hours) private_hours="$2"; shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
for n in "${keep}" "${grace_days}" "${private_hours}"; do
    [[ "${n}" =~ ^[0-9]+$ ]] || { echo "expected a non-negative integer, got '${n}'" >&2; exit 2; }
done
[ "${keep}" -ge 1 ] || { echo "--keep must be at least 1" >&2; exit 2; }
repo="$(cd "$(dirname "$0")/.." && pwd)"

hours_ago() { date -u -d "-$1 hours" +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -v-"$1"H +%Y-%m-%dT%H:%M:%S; }
grace_cutoff=$(hours_ago $((grace_days * 24)))
private_cutoff=$(hours_ago "${private_hours}")

# Reads describe-images output; prints one JSON object per AMI to prune.
select_stale() {
    jq -c --argjson keep "${keep}" --arg grace "${grace_cutoff}" --arg private "${private_cutoff}" '
        map(. + {k: ([.Tags[] | select(.Key | IN("sprintr:os","sprintr:os-version","sprintr:arch")) | .Value] | sort | join("/"))})
        | group_by(.k)[]
        | (map(select(.Public)) | sort_by(.CreationDate) | reverse) as $pub
        | ( [range($keep; $pub | length)
                # $pub[i - keep] is the newer image whose arrival pushed $pub[i]
                # out of the newest keep.
                | select($pub[. - $keep].CreationDate < $grace)
                | $pub[.] + {why: "public, replaced before grace cutoff"}]
          + [.[] | select(.Public | not) | select(.CreationDate < $private)
                | . + {why: "private, older than private cutoff"}] )[]
        | {id: .ImageId, name: .Name, why, snapshots: [.BlockDeviceMappings[].Ebs.SnapshotId // empty]}'
}

regions=$(grep -vE '^\s*(#|$)' "${repo}/regions.txt")
for r in ${regions}; do
    stale=$(aws ec2 describe-images --region "${r}" --owners self \
        --filters Name=tag:sprintr:managed,Values=true --query Images --output json | select_stale)

    [ -z "${stale}" ] && { echo "${r}: nothing to prune"; continue; }

    while read -r img; do
        id=$(jq -r .id <<<"${img}")
        echo "${r}: prune $(jq -r .name <<<"${img}") (${id}; $(jq -r .why <<<"${img}"))"
        ${apply} || continue
        aws ec2 deregister-image --region "${r}" --image-id "${id}"
        for snap in $(jq -r '.snapshots[]' <<<"${img}"); do
            aws ec2 delete-snapshot --region "${r}" --snapshot-id "${snap}"
        done
    done <<<"${stale}"
done

${apply} || echo "dry run; pass --apply to deregister"
