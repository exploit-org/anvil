#!/usr/bin/env bash
#
# Builds, tests and verifies the native libraries bundled by the Anvil natives
# artifacts. See natives/README.md for the full flow.
#
#   build-natives.sh fetch               download and authenticate pinned sources
#   build-natives.sh build <platform>    build, test and verify one platform
#   build-natives.sh verify <platform>   re-verify an already staged platform
#
# Platforms: linux-amd64 linux-aarch64 macos-aarch64 macos-amd64
#
# Linux platforms are built natively inside manylinux_2_28 (see
# build-linux-in-docker.sh) so the binaries run on glibc 2.28 and newer.
# macos-amd64 may be cross-built on Apple silicon; its tests then run under Rosetta.

set -euo pipefail

NATIVES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${NATIVES_DIR}/.." && pwd)"
PROPS="${NATIVES_DIR}/libraries.properties"
OUT_DIR="${NATIVES_DIR}/build"
SOURCES_DIR="${OUT_DIR}/sources"
STAGE_ROOT="${OUT_DIR}/stage"
WORK_ROOT="${NATIVES_WORK_DIR:-${OUT_DIR}/work}"

LIBRARIES=(gmp secp256k1 sodium)
PLATFORMS=(linux-amd64 linux-aarch64 macos-aarch64 macos-amd64)

MACOS_DEPLOYMENT_TARGET=11.0
MAX_GLIBC=2.28
LINUX_ALLOWED_NEEDED="libc.so.6 libm.so.6 libpthread.so.0 libdl.so.2 ld-linux-x86-64.so.2 ld-linux-aarch64.so.1"

# Every enabled libsecp256k1 module must export its entry point, so a dropped
# module flag fails verification instead of shipping silently.
SECP256K1_MODULE_SYMBOLS="secp256k1_ecdh secp256k1_ecdsa_recover secp256k1_keypair_create \
secp256k1_schnorrsig_sign32 secp256k1_musig_pubkey_agg secp256k1_ellswift_create \
secp256k1_silentpayments_recipient_label_create"

log() { printf '\n==> %s\n' "$*" >&2; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

prop() {
    local value
    value="$(sed -n "s/^$1=//p" "${PROPS}")"
    [[ -n "${value}" ]] || fail "missing $1 in ${PROPS}"
    printf '%s' "${value}"
}

prop_optional() { sed -n "s/^$1=//p" "${PROPS}"; }

upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

jobs() { getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu; }

version_le() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]; }

# ---------------------------------------------------------------------------
# Sources

# Downloads over HTTPS with retries. The integrity of the result rests on the
# pinned SHA-256 alone, so any mirror serving the same bytes is acceptable.
download() {
    curl --fail --location --silent --show-error \
        --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout 20 --retry 3 --retry-delay 5 --retry-connrefused \
        -o "$2" "$1"
}

fetch_one() {
    local lib="$1" key archive url expected actual target
    key="$(upper "${lib}")"
    archive="$(prop "${key}_ARCHIVE")"
    expected="$(prop "${key}_SHA256")"
    target="${SOURCES_DIR}/${archive}"

    mkdir -p "${SOURCES_DIR}"
    if [[ ! -f "${target}" ]]; then
        # shellcheck disable=SC2046
        for url in "$(prop "${key}_URL")" $(prop_optional "${key}_MIRRORS"); do
            log "Downloading ${url}"
            if download "${url}" "${target}.part"; then
                mv "${target}.part" "${target}"
                break
            fi
            rm -f "${target}.part"
            log "Download failed: ${url}"
        done
        [[ -f "${target}" ]] || fail "${archive}: every download source failed"
    fi

    actual="$(sha256_of "${target}")"
    if [[ "${actual}" != "${expected}" ]]; then
        rm -f "${target}"
        fail "${archive}: SHA-256 ${actual} does not match pinned ${expected}"
    fi
}

fetch_all() {
    for lib in "${LIBRARIES[@]}"; do fetch_one "${lib}"; done
    log "Sources authenticated in ${SOURCES_DIR}"
}

extract() {
    local lib="$1" dest="$2" archive
    archive="${SOURCES_DIR}/$(prop "$(upper "${lib}")_ARCHIVE")"
    rm -rf "${dest}"
    mkdir -p "${dest}"
    tar -xf "${archive}" -C "${dest}" --strip-components=1
}

# ---------------------------------------------------------------------------
# Platform setup

PLATFORM=""
OS=""
ARCH=""
CROSS=0
LIB_EXT=""

select_platform() {
    PLATFORM="$1"
    case "${PLATFORM}" in
        linux-amd64)   OS=linux; ARCH=x86_64 ;;
        linux-aarch64) OS=linux; ARCH=aarch64 ;;
        macos-aarch64) OS=macos; ARCH=arm64 ;;
        macos-amd64)   OS=macos; ARCH=x86_64 ;;
        *) fail "unknown platform '${PLATFORM}'; expected one of: ${PLATFORMS[*]}" ;;
    esac

    local host_os host_arch
    host_os="$(uname -s)"
    host_arch="$(uname -m)"
    [[ "${host_arch}" == "aarch64" ]] && host_arch=arm64

    if [[ "${OS}" == linux ]]; then
        [[ "${host_os}" == Linux ]] || fail "${PLATFORM} must be built on Linux (use build-linux-in-docker.sh)"
        local want="${ARCH}"
        [[ "${want}" == aarch64 ]] && want=arm64
        [[ "${host_arch}" == "${want}" ]] || fail "${PLATFORM} must be built natively; host is ${host_arch}"
        LIB_EXT=so
    else
        [[ "${host_os}" == Darwin ]] || fail "${PLATFORM} must be built on macOS"
        if [[ "${host_arch}" != "${ARCH}" ]]; then
            [[ "${ARCH}" == x86_64 && "${host_arch}" == arm64 ]] || fail "cannot build ${PLATFORM} on ${host_arch}"
            arch -x86_64 /usr/bin/true 2>/dev/null || fail "Rosetta is required to test ${PLATFORM} on Apple silicon"
            CROSS=1
        fi
        LIB_EXT=dylib
        export MACOSX_DEPLOYMENT_TARGET="${MACOS_DEPLOYMENT_TARGET}"
        export CC="clang -arch ${ARCH}"
    fi

    if [[ "${OS}" == linux ]]; then
        export CC="${CC:-gcc}"
        export LDFLAGS="-Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack"
    fi
    export LC_ALL=C
}

autotools_host_flags() {
    if [[ "${OS}" == macos ]]; then
        local build_arch=aarch64
        [[ "$(uname -m)" == x86_64 ]] && build_arch=x86_64
        local gnu_arch="${ARCH}"
        [[ "${gnu_arch}" == arm64 ]] && gnu_arch=aarch64
        printf -- '--build=%s-apple-darwin%s --host=%s-apple-darwin%s' \
            "${build_arch}" "$(uname -r)" "${gnu_arch}" "$(uname -r)"
    else
        printf -- '--build=%s-unknown-linux-gnu --host=%s-unknown-linux-gnu' "${ARCH}" "${ARCH}"
    fi
}

# ---------------------------------------------------------------------------
# Library builds. Each one installs into ${work}/prefix and echoes its
# configuration so it can be recorded in BUILDINFO.

build_gmp() {
    local work="$1" src="$1/src" flags
    extract gmp "${src}"

    # GMP tunes for the build CPU unless told otherwise. x86_64 uses a fat
    # binary with runtime CPU dispatch; other targets use an explicit generic
    # triplet so no CPU-specific instructions are selected.
    flags="--enable-shared --disable-static --disable-cxx --with-pic --disable-dependency-tracking"
    if [[ "${ARCH}" == x86_64 ]]; then
        flags="${flags} --enable-fat"
    fi
    flags="${flags} $(autotools_host_flags)"

    (
        cd "${src}"
        # shellcheck disable=SC2086
        ./configure --prefix="${work}/prefix" ${flags} >&2
        make -j"$(jobs)" >&2
        make check -j"$(jobs)" >&2
        make install >&2
    )
    BUILT_LIB="$(find "${work}/prefix/lib" -name "libgmp.*${LIB_EXT}*" -type f | head -1)"
    BUILD_CONFIG="./configure ${flags}"
    BUILD_TESTS="make check"
}

build_secp256k1() {
    local work="$1" src="$1/src" bld="$1/cmake" args
    extract secp256k1 "${src}"

    args=(
        -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_INSTALL_PREFIX="${work}/prefix"
        -DCMAKE_INSTALL_LIBDIR=lib
        -DBUILD_SHARED_LIBS=ON
        -DSECP256K1_EXPERIMENTAL=OFF
        -DSECP256K1_ASM=AUTO
        -DSECP256K1_ENABLE_MODULE_ECDH=ON
        -DSECP256K1_ENABLE_MODULE_RECOVERY=ON
        -DSECP256K1_ENABLE_MODULE_EXTRAKEYS=ON
        -DSECP256K1_ENABLE_MODULE_SCHNORRSIG=ON
        -DSECP256K1_ENABLE_MODULE_MUSIG=ON
        -DSECP256K1_ENABLE_MODULE_ELLSWIFT=ON
        -DSECP256K1_ENABLE_MODULE_SILENTPAYMENTS=ON
        -DSECP256K1_BUILD_BENCHMARK=OFF
        -DSECP256K1_BUILD_TESTS=ON
        -DSECP256K1_BUILD_EXHAUSTIVE_TESTS=ON
        -DSECP256K1_BUILD_EXAMPLES=OFF
    )

    local ctime=0
    if [[ "${OS}" == linux ]] && command -v valgrind >/dev/null 2>&1; then
        args+=(-DSECP256K1_VALGRIND=ON -DSECP256K1_BUILD_CTIME_TESTS=ON)
        ctime=1
    else
        args+=(-DSECP256K1_BUILD_CTIME_TESTS=OFF)
    fi

    if [[ "${OS}" == macos ]]; then
        # CMake passes its own -arch; a CC with -arch would duplicate it.
        args+=(-DCMAKE_C_COMPILER=clang -DCMAKE_OSX_ARCHITECTURES="${ARCH}"
               -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOS_DEPLOYMENT_TARGET}")
    else
        args+=(-DCMAKE_SHARED_LINKER_FLAGS="${LDFLAGS}")
    fi

    (
        cmake -S "${src}" -B "${bld}" "${args[@]}" >&2
        cmake --build "${bld}" -j"$(jobs)" >&2
        ctest --test-dir "${bld}" --output-on-failure -j"$(jobs)" >&2
        if [[ "${ctime}" == 1 ]]; then
            valgrind --error-exitcode=42 "${bld}/bin/ctime_tests" >&2
        fi
        cmake --install "${bld}" >&2
    )
    BUILT_LIB="$(find "${work}/prefix/lib" -name "libsecp256k1.*${LIB_EXT}*" -type f | head -1)"
    BUILD_CONFIG="cmake ${args[*]/#-DCMAKE_INSTALL_PREFIX=*/}"
    BUILD_TESTS="ctest (tests, exhaustive_tests)"
    [[ "${ctime}" == 1 ]] && BUILD_TESTS="${BUILD_TESTS}; valgrind ctime_tests"
    return 0
}

build_sodium() {
    local work="$1" src="$1/src" flags
    extract sodium "${src}"

    # --disable-minimal keeps crypto_core_ed25519_* and the noclamp scalar
    # multiplication that ecc-ed25519 needs. --enable-opt is not used: it
    # would tune for the build CPU. libsodium dispatches SIMD at runtime.
    flags="--enable-shared --disable-static --disable-minimal --with-pic --disable-dependency-tracking"
    flags="${flags} $(autotools_host_flags)"

    (
        cd "${src}"
        # shellcheck disable=SC2086
        ./configure --prefix="${work}/prefix" ${flags} >&2
        make -j"$(jobs)" >&2
        make check -j"$(jobs)" >&2
        make install >&2
    )
    BUILT_LIB="$(find "${work}/prefix/lib" -name "libsodium.*${LIB_EXT}*" -type f | head -1)"
    BUILD_CONFIG="./configure ${flags}"
    BUILD_TESTS="make check"
}

# ---------------------------------------------------------------------------
# Staging

stage_library() {
    local lib="$1" built="$2" stage="$3"
    local out="${stage}/lib${lib}.${LIB_EXT}"

    [[ -n "${built}" && -f "${built}" ]] || fail "${lib}: shared library was not produced"
    cp "${built}" "${out}"
    chmod 0644 "${out}"

    if [[ "${OS}" == linux ]]; then
        strip --strip-unneeded "${out}"
    else
        install_name_tool -id "@rpath/lib${lib}.dylib" "${out}"
        strip -x "${out}"
        codesign --force --sign - "${out}" >&2
    fi
}

stage_licenses() {
    local lib="$1" src="$2" stage="$3" dest files
    dest="${stage}/licenses/${lib}"
    mkdir -p "${dest}"
    case "${lib}" in
        gmp)       files="COPYING COPYINGv2 COPYINGv3 COPYING.LESSERv3 AUTHORS README" ;;
        secp256k1) files="COPYING" ;;
        sodium)    files="LICENSE AUTHORS" ;;
    esac
    for f in ${files}; do
        [[ -f "${src}/${f}" ]] || fail "${lib}: upstream license file ${f} is missing"
        cp "${src}/${f}" "${dest}/${f}"
    done
}

compiler_id() {
    if [[ "${OS}" == macos ]]; then
        clang --version | head -1
    else
        ${CC} --version | head -1
    fi
}

write_buildinfo() {
    local lib="$1" stage="$2" key binary
    key="$(upper "${lib}")"
    binary="${stage}/lib${lib}.${LIB_EXT}"
    {
        printf 'library=%s\n' "${lib}"
        printf 'version=%s\n' "$(prop "${key}_VERSION")"
        printf 'platform=%s\n' "${PLATFORM}"
        printf 'source.url=%s\n' "$(prop "${key}_URL")"
        printf 'source.sha256=%s\n' "$(prop "${key}_SHA256")"
        printf 'build.configuration=%s\n' "${BUILD_CONFIG}"
        printf 'build.compiler=%s\n' "$(compiler_id)"
        printf 'build.cross=%s\n' "${CROSS}"
        [[ "${OS}" == macos ]] && printf 'build.macos.min=%s\n' "${MACOS_DEPLOYMENT_TARGET}"
        [[ "${OS}" == linux ]] && printf 'build.glibc.max=%s\n' "${MAX_GLIBC}"
        printf 'tests=%s\n' "${BUILD_TESTS}"
        printf 'binary=%s\n' "lib${lib}.${LIB_EXT}"
        printf 'binary.sha256=%s\n' "$(sha256_of "${binary}")"
    } > "${stage}/BUILDINFO-${lib}.properties"
}

build_platform() {
    select_platform "$1"
    fetch_all

    local stage="${STAGE_ROOT}/${PLATFORM}"
    rm -rf "${stage}"
    mkdir -p "${stage}"

    for lib in "${LIBRARIES[@]}"; do
        local work="${WORK_ROOT}/${PLATFORM}/${lib}"
        rm -rf "${work}"
        mkdir -p "${work}"
        log "Building ${lib} for ${PLATFORM}"
        BUILT_LIB=""
        BUILD_CONFIG=""
        BUILD_TESTS=""
        "build_${lib}" "${work}"
        stage_library "${lib}" "${BUILT_LIB}" "${stage}"
        stage_licenses "${lib}" "${work}/src" "${stage}"
        write_buildinfo "${lib}" "${stage}"
    done

    verify_platform "${PLATFORM}"
}

# ---------------------------------------------------------------------------
# Verification

binding_symbols() {
    local lib="$1" dirs
    case "${lib}" in
        gmp)       dirs="bigint/src/main/java/org/exploit/bigint/gmp/bindings" ;;
        secp256k1) dirs="ecc-secp256k1/src/main/java/org/exploit/ecc/secp256k1/bindings" ;;
        sodium)    dirs="ecc-ed25519/src/main/java/org/exploit/sodium/bindings xchacha20-poly1305/src/main/java/org/exploit/sodium/bindings" ;;
    esac
    (
        cd "${REPO_DIR}"
        # shellcheck disable=SC2086
        grep -rhoE 'findOrThrow\("[A-Za-z0-9_]+"\)' ${dirs} | sed -E 's/findOrThrow\("(.*)"\)/\1/'
    ) | sort -u
}

required_symbols() {
    local lib="$1"
    binding_symbols "${lib}"
    if [[ "${lib}" == secp256k1 ]]; then
        # shellcheck disable=SC2086
        printf '%s\n' ${SECP256K1_MODULE_SYMBOLS}
    fi
}

exported_symbols() {
    if [[ "${OS}" == linux ]]; then
        nm -D --defined-only "$1" | awk '{print $NF}'
    else
        nm -gU "$1" | awk '{print $NF}' | sed 's/^_//'
    fi
}

verify_linux_binary() {
    local file="$1" machine needed glibc stack
    machine="$(readelf -hW "${file}" | sed -n 's/^ *Machine: *//p')"
    case "${ARCH}" in
        x86_64)  [[ "${machine}" == *X86-64* ]] || fail "${file}: machine is '${machine}'" ;;
        aarch64) [[ "${machine}" == AArch64 ]] || fail "${file}: machine is '${machine}'" ;;
    esac

    needed="$(readelf -dW "${file}" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')"
    for dep in ${needed}; do
        [[ " ${LINUX_ALLOWED_NEEDED} " == *" ${dep} "* ]] || fail "${file}: unexpected dependency ${dep}"
    done

    glibc="$(objdump -T "${file}" | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/GLIBC_//' | sort -uV | tail -1)"
    if [[ -n "${glibc}" ]]; then
        version_le "${glibc}" "${MAX_GLIBC}" || fail "${file}: requires GLIBC_${glibc} > ${MAX_GLIBC}"
    fi

    stack="$(readelf -lW "${file}" | awk '$1 == "GNU_STACK" {print $7}')"
    [[ "${stack}" == RW ]] || fail "${file}: GNU_STACK flags are '${stack}', expected RW"
    readelf -lW "${file}" | grep -q GNU_RELRO || fail "${file}: no RELRO segment"
    readelf -dW "${file}" | grep -qE '\(FLAGS\).*BIND_NOW|\(FLAGS_1\).*NOW' || fail "${file}: not linked with -z now"
    if readelf -dW "${file}" | grep -q TEXTREL; then fail "${file}: contains text relocations"; fi
    if readelf -SW "${file}" | grep -q '\.debug_'; then fail "${file}: debug sections were not stripped"; fi
}

verify_macos_binary() {
    local file="$1" lib="$2" archs deps minos
    archs="$(lipo -archs "${file}")"
    [[ "${archs}" == "${ARCH}" ]] || fail "${file}: architectures '${archs}', expected ${ARCH}"

    deps="$(otool -L "${file}" | tail -n +2 | awk '{print $1}')"
    for dep in ${deps}; do
        [[ "${dep}" == "@rpath/lib${lib}.dylib" || "${dep}" == /usr/lib/libSystem.B.dylib ]] \
            || fail "${file}: unexpected dependency ${dep}"
    done

    minos="$(otool -l "${file}" | awk '/LC_BUILD_VERSION/ {seen=1} seen && $1 == "minos" {print $2; exit}')"
    [[ -n "${minos}" ]] || fail "${file}: no LC_BUILD_VERSION"
    version_le "${minos}" "${MACOS_DEPLOYMENT_TARGET}" || fail "${file}: minimum macOS ${minos} > ${MACOS_DEPLOYMENT_TARGET}"

    codesign --verify --strict "${file}" || fail "${file}: code signature is invalid"
}

verify_platform() {
    [[ -n "${OS}" ]] || select_platform "$1"
    local stage="${STAGE_ROOT}/${PLATFORM}"
    [[ -d "${stage}" ]] || fail "nothing staged for ${PLATFORM}"

    for lib in "${LIBRARIES[@]}"; do
        local file="${stage}/lib${lib}.${LIB_EXT}" info="${stage}/BUILDINFO-${lib}.properties"
        log "Verifying ${file#"${OUT_DIR}"/}"
        [[ -f "${file}" ]] || fail "missing ${file}"
        [[ -f "${info}" ]] || fail "missing ${info}"
        [[ -d "${stage}/licenses/${lib}" ]] || fail "missing licenses for ${lib}"

        local recorded
        recorded="$(sed -n 's/^binary.sha256=//p' "${info}")"
        [[ "${recorded}" == "$(sha256_of "${file}")" ]] || fail "${file}: SHA-256 differs from BUILDINFO"

        if [[ "${OS}" == linux ]]; then
            verify_linux_binary "${file}"
        else
            verify_macos_binary "${file}" "${lib}"
        fi

        local missing
        missing="$(comm -23 <(required_symbols "${lib}" | sort -u) <(exported_symbols "${file}" | sort -u))"
        [[ -z "${missing}" ]] || fail "${file}: missing exported symbols:
${missing}"
    done
    log "${PLATFORM}: all checks passed"
}

# ---------------------------------------------------------------------------

case "${1:-}" in
    fetch)  fetch_all ;;
    build)  [[ $# -eq 2 ]] || fail "usage: $0 build <platform>"; build_platform "$2" ;;
    verify) [[ $# -eq 2 ]] || fail "usage: $0 verify <platform>"; select_platform "$2"; verify_platform "$2" ;;
    *) fail "usage: $0 fetch | build <platform> | verify <platform>
platforms: ${PLATFORMS[*]}" ;;
esac
