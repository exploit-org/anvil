#!/usr/bin/env bash
#
# Builds one Linux platform inside a pinned manylinux_2_28 container, so the
# libraries depend on nothing newer than glibc 2.28.
#
#   build-linux-in-docker.sh linux-amd64|linux-aarch64
#
# The repository is mounted into the container; compilation happens in the
# container's own /tmp and only natives/build/{sources,stage} are written back.
# On a host of the other architecture Docker runs the image under emulation:
# correct, but several times slower.

set -euo pipefail

NATIVES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${NATIVES_DIR}/.." && pwd)"

# Pinned by digest; update deliberately together with natives/README.md.
IMAGE_AMD64="quay.io/pypa/manylinux_2_28_x86_64@sha256:138aa47510791068def4919c447e639cbcf5b40ccd70950015782bfda3f0503f"
IMAGE_AARCH64="quay.io/pypa/manylinux_2_28_aarch64@sha256:e54f92a88be36c7a085264875afa7d21251f20dd9dccc9e2fbddaa554f45ba82"

platform="${1:-}"
case "${platform}" in
    linux-amd64)   image="${IMAGE_AMD64}";   docker_platform=linux/amd64 ;;
    linux-aarch64) image="${IMAGE_AARCH64}"; docker_platform=linux/arm64 ;;
    *) echo "usage: $0 linux-amd64|linux-aarch64" >&2; exit 1 ;;
esac

mkdir -p "${NATIVES_DIR}/build/sources" "${NATIVES_DIR}/build/stage"

# valgrind enables libsecp256k1's constant-time checks (ctime_tests).
docker run --rm \
    --platform "${docker_platform}" \
    --volume "${REPO_DIR}:/anvil" \
    --env NATIVES_WORK_DIR=/tmp/natives-work \
    --env HOST_UID="$(id -u)" \
    --env HOST_GID="$(id -g)" \
    "${image}" \
    bash -euo pipefail -c '
        dnf install -y --quiet valgrind valgrind-devel >/dev/null
        status=0
        /anvil/natives/build-natives.sh build "$0" || status=$?
        chown -R "${HOST_UID}:${HOST_GID}" /anvil/natives/build/sources /anvil/natives/build/stage
        exit "${status}"
    ' "${platform}"
