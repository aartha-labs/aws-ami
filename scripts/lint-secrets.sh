#!/bin/bash
# Enforce the "no secret enters the build instance" rule on the Packer files.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
status=0

if grep -nE '^\s*(iam_instance_profile|temporary_iam_instance_profile_policy_document|user_data|user_data_file)\s*=' \
    "${repo}"/packer/*.pkr.hcl; then
    echo "error: build instance must not get an instance profile or EC2 user data" >&2
    status=1
fi

if awk '/environment_vars/,/\]/' "${repo}"/packer/*.pkr.hcl | grep -nE '(TOKEN|SECRET|PASSWORD|AWS_)[A-Z_]*='; then
    echo "error: secret-looking environment variable passed to a provisioner" >&2
    status=1
fi

[ "${status}" -eq 0 ] && echo "secret lint passed"
exit "${status}"
