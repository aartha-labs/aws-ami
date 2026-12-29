#!/bin/bash
# Run the bake provisioners inside the distro's container image: fast PR
# feedback with no AWS credentials or cost.
#
#   scripts/simulate.sh <distro> <x86_64|arm64>
#
# Checks the bake only (packages, runner, manifest). It says nothing about
# Sprintr compatibility or cloud-init/sshd behavior; containers are not
# representative of those, which the AMI smoke test covers on real EC2.
set -euo pipefail

distro="${1:?distro (file name in distros/ without .pkrvars.hcl)}"
arch="${2:?arch}"
repo="$(cd "$(dirname "$0")/.." && pwd)"
varfile="${repo}/distros/${distro}.pkrvars.hcl"
[ -f "${varfile}" ] || { echo "unknown distro ${distro}" >&2; exit 2; }

case "${distro}" in
    ubuntu-*) image="ubuntu:${distro#ubuntu-}" ;;
    al2023) image="amazonlinux:2023" ;;
    centos-stream-*) image="quay.io/centos/centos:stream${distro#centos-stream-}" ;;
    *) echo "no container image mapped for ${distro}" >&2; exit 2 ;;
esac
case "${arch}" in
    x86_64) platform=linux/amd64; runner_arch=x64 ;;
    arm64) platform=linux/arm64; runner_arch=arm64 ;;
    *) echo "unsupported arch ${arch}" >&2; exit 2 ;;
esac

hcl() { sed -nE "s/^$1 *= *\"(.*)\"/\1/p" "${varfile}"; }

docker run --rm --platform "${platform}" -v "${repo}:/repo:ro" \
    -e OS_ID="$(hcl os_id)" -e OS_VERSION="$(hcl os_version)" -e ARCH="${arch}" \
    -e RUNNER_VERSION="$(jq -r .version "${repo}/runner-version.json")" \
    -e RUNNER_SHA256="$(jq -r ".sha256.${runner_arch}" "${repo}/runner-version.json")" \
    -e BUILD_USER=root -e SIMULATE=1 \
    -e SOURCE_AMI=simulate -e BUILD_SHA=simulate -e BUILT_AT=simulate \
    "${image}" bash -c '
        set -e
        for s in 10-base-packages 20-install-runner 30-os-tuning 40-manifest 80-validate; do
            echo "::group::${s}"
            if ! bash "/repo/provision/${s}.sh" >"/tmp/${s}.log" 2>&1; then
                echo "::endgroup::"
                tail -n 40 "/tmp/${s}.log"
                echo "SIMULATE FAIL ${s}"
                exit 1
            fi
            grep -E "^(VALIDATE|warning)" "/tmp/${s}.log" || true
            echo "::endgroup::"
            echo "SIMULATE OK ${s}"
        done'
