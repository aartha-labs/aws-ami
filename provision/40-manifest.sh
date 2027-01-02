#!/bin/bash
# Describe the bake so launch-time bootstraps can detect a baked image and
# skip the dependency install and runner download.
# Bump "schema" (and the gitsnap:manifest-schema tag) on breaking changes.
set -euo pipefail

: "${OS_ID:?}" "${OS_VERSION:?}" "${ARCH:?}" "${RUNNER_VERSION:?}"

runner_arch=x64
[ "${ARCH}" = "arm64" ] && runner_arch=arm64

install -d -m 0755 /etc/gitsnap
cat > /etc/gitsnap/ami-manifest.json <<JSON
{
  "schema": 1,
  "os_id": "${OS_ID}",
  "os_version": "${OS_VERSION}",
  "arch": "${ARCH}",
  "runner_version": "${RUNNER_VERSION}",
  "runner_path": "/opt/actions-runner/${RUNNER_VERSION}",
  "runner_tarball": "/opt/actions-runner/cache/actions-runner-linux-${runner_arch}-${RUNNER_VERSION}.tar.gz",
  "deps_installed": true,
  "source_ami": "${SOURCE_AMI:-unknown}",
  "build_sha": "${BUILD_SHA:-unknown}",
  "built_at": "${BUILT_AT:-unknown}"
}
JSON
chmod 0644 /etc/gitsnap/ami-manifest.json
cat /etc/gitsnap/ami-manifest.json
