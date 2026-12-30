#!/bin/bash
# Download, verify and unpack actions/runner into /opt. Native libraries are
# installed by 10-base-packages.sh; the runner's own installer runs as a
# best-effort extra and 80-validate.sh is the real gate.
set -euo pipefail

: "${RUNNER_VERSION:?}" "${RUNNER_SHA256:?}" "${ARCH:?}"

case "${ARCH}" in
    x86_64) runner_arch=x64 ;;
    arm64 | aarch64) runner_arch=arm64 ;;
    *) echo "error: unsupported arch ${ARCH}" >&2; exit 1 ;;
esac

base=/opt/actions-runner
cache="${base}/cache"
dest="${base}/${RUNNER_VERSION}"
tarball="actions-runner-linux-${runner_arch}-${RUNNER_VERSION}.tar.gz"
url="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${tarball}"

install -d -m 0755 "${cache}" "${dest}"
curl -fsSL --retry 5 --retry-delay 5 -o "${cache}/${tarball}" "${url}"
echo "${RUNNER_SHA256}  ${cache}/${tarball}" | sha256sum -c -

tar xzf "${cache}/${tarball}" -C "${dest}"
chown -R root:root "${base}"
chmod -R go-w "${base}"
ln -sfn "${dest}" "${base}/current"

if ! "${dest}/bin/installdependencies.sh"; then
    echo "warning: runner bin/installdependencies.sh failed on this distro; relying on 10-base-packages.sh" >&2
fi
