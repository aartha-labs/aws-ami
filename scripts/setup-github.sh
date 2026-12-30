#!/bin/bash
# One-time GitHub configuration for the AMI pipeline. Run after terraform/ci
# has been applied (in Terraform Cloud), by someone with admin on the repo.
#
#   scripts/setup-github.sh <reviewer-login> [<reviewer-login> ...]
#
# Creates:
#   public-ami        required reviewers, main only. Gates promote in build.yml
#                     and is the only way to assume the publish role.
#   ami-maintenance   main only, no reviewers. prune.yml assumes the prune
#                     role from it; that role can delete but never share.
# Sets repository variables AWS_BUILD_ROLE_ARN, AWS_PUBLISH_ROLE_ARN and
# AWS_PRUNE_ROLE_ARN.
# Hardens the repo: a "main" ruleset on the default branch (no deletion or
# force-push, PRs required, admins bypass), a read-only default GITHUB_TOKEN,
# approval for every external contributor's fork PR, and required SHA pinning.
#
# Role ARNs: taken from the environment variables of the same name when set
# (e.g. copied from the Terraform Cloud run outputs); otherwise looked up with
# `aws iam get-role` using the fixed role names from terraform/ci/roles.tf,
# which also confirms the apply created them. No local Terraform state needed.
set -euo pipefail

[ $# -ge 1 ] || { echo "usage: $0 <reviewer-login>..." >&2; exit 2; }
repo="${GITHUB_REPO:-sprintr-dev/aws-ami}"
root="$(cd "$(dirname "$0")/.." && pwd)"

# Required reviewers on private repos need GitHub Enterprise; on Free/Pro/Team
# they only work on public repos. Without them the publish gate is open, so
# refuse rather than half-configure.
visibility=$(gh api "repos/${repo}" --jq .visibility)
plan=$(gh api "orgs/${repo%%/*}" --jq '.plan.name // ""' 2>/dev/null || true)
if [ "${visibility}" != "public" ] && [ "${plan}" != "enterprise" ]; then
    echo "error: ${repo} is ${visibility} on the '${plan:-unknown}' plan; required reviewers need a public repo or GitHub Enterprise" >&2
    exit 1
fi

# terraform/ci trusts "<sub prefix>:..." subjects; warn if the repo's prefix differs.
prefix=$(gh api "repos/${repo}/actions/oidc/customization/sub" --jq .sub_claim_prefix)
grep -qF "\"${prefix}\"" "${root}/terraform/ci/variables.tf" ||
    echo "warning: OIDC sub prefix is '${prefix}'; update github_oidc_sub_prefix in terraform/ci/variables.tf" >&2

# Resolve role ARNs before changing anything on GitHub.
role_arn() { # <env-var> <role-name>
    local override="${!1:-}"
    if [ -n "${override}" ]; then
        echo "${override}"
    elif ! aws iam get-role --role-name "$2" --query Role.Arn --output text 2>/dev/null; then
        echo "error: role $2 not found; apply terraform/ci first or set $1" >&2
        return 1
    fi
}
build_arn=$(role_arn AWS_BUILD_ROLE_ARN sprintr-ami-build)
publish_arn=$(role_arn AWS_PUBLISH_ROLE_ARN sprintr-ami-publish)
prune_arn=$(role_arn AWS_PRUNE_ROLE_ARN sprintr-ami-prune)
for arn in "${build_arn}" "${publish_arn}" "${prune_arn}"; do
    [[ "${arn}" =~ ^arn:aws:iam::[0-9]{12}:role/sprintr-ami-(build|publish|prune)$ ]] ||
        { echo "error: unexpected role ARN '${arn}'" >&2; exit 1; }
done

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

# Verify the gate actually took effect.
rules=$(gh api "repos/${repo}/environments/public-ami" --jq '[.protection_rules[].type] | join(",")')
for env in public-ami ami-maintenance; do
    custom=$(gh api "repos/${repo}/environments/${env}" --jq '.deployment_branch_policy.custom_branch_policies // false')
    [ "${custom}" = "true" ] || { echo "error: ${env} is not restricted to main" >&2; exit 1; }
done
grep -q required_reviewers <<<"${rules}" || { echo "error: public-ami has no required reviewers (rules: ${rules:-none})" >&2; exit 1; }
echo "verified: public-ami requires reviewers; both environments are main-only"

# Default branch: no deletion or force-push, changes via PR. Admins (repository
# role 5) bypass, so a solo maintainer can still push. Zero approvals because
# nobody can approve their own PR.
ruleset_body=$(jq -n '{
    name: "main", target: "branch", enforcement: "active",
    conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}},
    bypass_actors: [
        {actor_id: 1, actor_type: "OrganizationAdmin", bypass_mode: "always"},
        {actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always"}
    ],
    rules: [
        {type: "deletion"},
        {type: "non_fast_forward"},
        {type: "pull_request", parameters: {
            required_approving_review_count: 0,
            dismiss_stale_reviews_on_push: false,
            require_code_owner_review: false,
            require_last_push_approval: false,
            required_review_thread_resolution: false
        }}
    ]
}')
ruleset_id=$(gh api "repos/${repo}/rulesets" --jq '.[] | select(.name == "main" and .source_type == "Repository") | .id')
if [ -n "${ruleset_id}" ]; then
    gh api -X PUT "repos/${repo}/rulesets/${ruleset_id}" --input - <<<"${ruleset_body}" >/dev/null
else
    ruleset_id=$(gh api -X POST "repos/${repo}/rulesets" --input - <<<"${ruleset_body}" --jq .id)
fi
# An empty include targets no branch at all and silently protects nothing.
targets=$(gh api "repos/${repo}/rulesets/${ruleset_id}" --jq '.conditions.ref_name.include | length')
[ "${targets}" -gt 0 ] || { echo "error: ruleset main targets no branch" >&2; exit 1; }
echo "ruleset main applied to the default branch"

# Workflows declare their own permissions; anything that forgets gets read-only.
# Actions may open PRs (runner-bump, the README AMI table); GitHub ties that to
# approving them too, which grants nothing here since main needs 0 approvals.
gh api -X PUT "repos/${repo}/actions/permissions/workflow" \
    -f default_workflow_permissions=read -F can_approve_pull_request_reviews=true
# The org policy caps this silently: the PUT succeeds but the value stays false.
[ "$(gh api "repos/${repo}/actions/permissions/workflow" --jq .can_approve_pull_request_reviews)" = true ] ||
    echo "warning: Actions still cannot create PRs; enable 'Allow GitHub Actions to create and approve pull requests' for the ${repo%%/*} org first" >&2
# Fork PRs only run after a maintainer approves them, not just first-timers'.
gh api -X PUT "repos/${repo}/actions/permissions/fork-pr-contributor-approval" \
    -f approval_policy=all_external_contributors
# Every action is pinned to a commit SHA; make GitHub enforce it.
gh api -X PUT "repos/${repo}/actions/permissions" \
    -F enabled=true -f allowed_actions=all -F sha_pinning_required=true
echo "actions hardened: read-only default token, fork PRs need approval, SHA pinning required"

gh variable set AWS_BUILD_ROLE_ARN --repo "${repo}" --body "${build_arn}"
gh variable set AWS_PUBLISH_ROLE_ARN --repo "${repo}" --body "${publish_arn}"
gh variable set AWS_PRUNE_ROLE_ARN --repo "${repo}" --body "${prune_arn}"

cat <<EOF
Done. Optional, by hand:
  - BOT_APP_ID variable + BOT_APP_PRIVATE_KEY secret: a GitHub App that can
    write to ${repo}, so runner-bump PRs trigger the lint workflow.
  - PRUNE_ENABLED=true once a dry-run prune looks right.
EOF
