#!/bin/bash
# Print the latest actions/runner release in runner-version.json format.
# The sha256 from the release notes must match GitHub's asset digest.
set -euo pipefail

release=$(gh api repos/actions/runner/releases/latest)
tag=$(jq -r .tag_name <<<"${release}")
version="${tag#v}"
body=$(jq -r .body <<<"${release}")

sha_for() {
    local arch="$1" notes digest
    notes=$(grep -oE "<!-- BEGIN SHA linux-${arch} -->[0-9a-f]{64}" <<<"${body}" | grep -oE '[0-9a-f]{64}$')
    digest=$(jq -r --arg n "actions-runner-linux-${arch}-${version}.tar.gz" \
        '.assets[] | select(.name == $n) | .digest // "" | sub("^sha256:"; "")' <<<"${release}")
    if [ -z "${notes}" ]; then
        echo "no sha256 for linux-${arch} in ${tag} release notes" >&2
        return 1
    fi
    if [ -n "${digest}" ] && [ "${digest}" != "${notes}" ]; then
        echo "sha256 mismatch for linux-${arch}: notes=${notes} asset=${digest}" >&2
        return 1
    fi
    echo "${notes}"
}

x64=$(sha_for x64)
arm64=$(sha_for arm64)
jq -n --arg v "${version}" --arg x "${x64}" --arg a "${arm64}" \
    '{version: $v, sha256: {x64: $x, arm64: $a}}'
