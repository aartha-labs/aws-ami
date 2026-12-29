#!/bin/bash
# One-time GitHub configuration for the AMI pipeline. Run after
# `terraform -chdir=terraform/ci apply`, by someone with admin on the repo.
#
#   scripts/setup-github.sh <reviewer-login> [<reviewer-login> ...]
#
# Creates:
#   public-ami        required reviewers, main only. Gates promote in build.yml
#                     and is the only way to assume the publish role.
#   ami-maintenance   main only, no reviewers. prune.yml assumes the prune
#                     role from it; that role can delete but never share.
# Sets repository variables AWS_BUILD_ROLE_ARN, AWS_PUBLISH_ROLE_ARN,
# AWS_PRUNE_ROLE_ARN and COMPAT_MODE from the Terraform outputs.
set -euo pipefail

[ $# -ge 1 ] || { echo "usage: $0 <reviewer-login>..." >&2; exit 2; }
repo="${GITHUB_REPO:-sprintr-dev/aws-ami}"
root="$(cd "$(dirname "$0")/.." && pwd)"

reviewers=$(for login in "$@"; do
    gh api "users/${login}" --jq '{type: "User", id: .id}'
done | jq -s .)

env_body() { # <reviewers-json>
    jq -n --argjson r "$1" '{
        reviewers: $r,
        deployment_branch_policy: {protected_branches: false, custom_branch_policies: true}
    }'
}

for env in public-ami ami-maintenance; do
    r='[]'
    [ "${env}" = public-ami ] && r="${reviewers}"
    env_body "${r}" | gh api -X PUT "repos/${repo}/environments/${env}" --input - >/dev/null
    # Only main may deploy to these environments.
    existing=$(gh api "repos/${repo}/environments/${env}/deployment-branch-policies" --jq '.branch_policies[].name')
    grep -qx main <<<"${existing}" ||
        gh api -X POST "repos/${repo}/environments/${env}/deployment-branch-policies" \
            -f name=main -f type=branch >/dev/null
    echo "environment ${env} configured"
done

tf_output() { terraform -chdir="${root}/terraform/ci" output -raw "$1"; }
gh variable set AWS_BUILD_ROLE_ARN --repo "${repo}" --body "$(tf_output build_role_arn)"
gh variable set AWS_PUBLISH_ROLE_ARN --repo "${repo}" --body "$(tf_output publish_role_arn)"
gh variable set AWS_PRUNE_ROLE_ARN --repo "${repo}" --body "$(tf_output prune_role_arn)"
gh variable set COMPAT_MODE --repo "${repo}" --body enforce

cat <<EOF
Done. Still to do by hand if wanted:
  - BOT_APP_ID variable + BOT_APP_PRIVATE_KEY secret (GitHub App with read access
    to sprintr-dev/sprintr and write to ${repo}); or a SPRINTR_REPO_TOKEN secret
    that can read sprintr-dev/sprintr. One of the two is required for the compat
    smoke test.
  - PRUNE_ENABLED=true once a dry-run prune looks right.
EOF
