#!/bin/bash
# Prune GitSnap AMIs in every region; deregister them and delete their
# snapshots. Dry run unless --apply.
#
#   scripts/prune.sh [--apply] [--keep N] [--grace-hours G] [--private-hours H]
#
# Per (os, os-version, arch) and region:
#   - Public AMIs: the newest N (default 1) are kept. An older one is pruned
#     once it has been out of the newest N for G hours (default 24), so runners
#     GitSnap launched from it just before the replacement keep booting.
#   - Private AMIs (never published: failed smoke tests, unapproved promotes,
#     copies from a failed promote) are pruned after H hours (default 24). They
#     never count towards N, so failed builds cannot push a public AMI out.
set -euo pipefail

apply=false
keep=1
grace_hours=24
private_hours=24
while [ $# -gt 0 ]; do
    case "$1" in
        --apply) apply=true ;;
        --keep) keep="$2"; shift ;;
        --grace-hours) grace_hours="$2"; shift ;;
        --private-hours) private_hours="$2"; shift ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
for n in "${keep}" "${grace_hours}" "${private_hours}"; do
    [[ "${n}" =~ ^[0-9]+$ ]] || { echo "expected a non-negative integer, got '${n}'" >&2; exit 2; }
done
[ "${keep}" -ge 1 ] || { echo "--keep must be at least 1" >&2; exit 2; }
repo="$(cd "$(dirname "$0")/.." && pwd)"

hours_ago() { date -u -d "-$1 hours" +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -v-"$1"H +%Y-%m-%dT%H:%M:%S; }
grace_cutoff=$(hours_ago "${grace_hours}")
private_cutoff=$(hours_ago "${private_hours}")

# Reads describe-images output; prints one JSON object per AMI to prune.
# LEGACY sprintr: remove once no sprintr-runner-* AMIs remain. The key accepts
# sprintr:* tags too, so the old AMIs group with (and are replaced by) GitSnap's.
select_stale() {
    jq -c --argjson keep "${keep}" --arg grace "${grace_cutoff}" --arg private "${private_cutoff}" '
        map(. + {k: ([.Tags[] | select(.Key | test("^(gitsnap|sprintr):(os|os-version|arch)$")) | .Value] | sort | join("/"))})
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
    # LEGACY sprintr: drop the sprintr:managed query once no sprintr-runner-*
    # AMIs remain.
    stale=$(for tag in gitsnap:managed sprintr:managed; do
        aws ec2 describe-images --region "${r}" --owners self \
            --filters "Name=tag:${tag},Values=true" --query Images --output json
    done | jq -s add | select_stale)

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
