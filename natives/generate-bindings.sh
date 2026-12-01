#!/usr/bin/env bash
#
# Regenerates Anvil's jextract bindings from the pinned, authenticated
# library sources, so the bindings always match the shipped binaries.
#
#   generate-bindings.sh           rewrite the bindings in the module sources
#   generate-bindings.sh --check   fail if the committed bindings differ
#
# What each binding contains is listed in natives/bindings/<name>.args.
# jextract is downloaded and checked against libraries.properties unless
# JEXTRACT points at a jextract 25 executable.
#
# The bindings assume an LP64 platform (64-bit C long), like every platform
# the natives are built for. Generate on macOS or Linux.

set -euo pipefail

NATIVES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${NATIVES_DIR}/.." && pwd)"
PROPS="${NATIVES_DIR}/libraries.properties"
BINDINGS_DIR="${NATIVES_DIR}/bindings"
WORK="${NATIVES_BINDINGS_WORK:-${NATIVES_DIR}/build/bindings}"
SOURCES_DIR="${NATIVES_DIR}/build/sources"

# name | module source root | package directory | header | include directory key
BINDINGS=(
    "gmp|bigint/src/main/java|org/exploit/bigint/gmp/bindings|gmp.h|gmp"
    "secp256k1|ecc-secp256k1/src/main/java|org/exploit/ecc/secp256k1/bindings|${BINDINGS_DIR}/secp256k1_all.h|secp256k1"
    "ed25519|ecc-ed25519/src/main/java|org/exploit/sodium/bindings|sodium.h|sodium"
    "xchacha20poly1305|xchacha20-poly1305/src/main/java|org/exploit/sodium/bindings|sodium.h|sodium"
)

log() { printf '\n==> %s\n' "$*" >&2; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
prop() {
    local value
    value="$(sed -n "s/^$1=//p" "${PROPS}")"
    [[ -n "${value}" ]] || fail "missing $1 in ${PROPS}"
    printf '%s' "${value}"
}
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
    else shasum -a 256 "$1" | awk '{print $1}'; fi
}
jobs() { getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu; }

mode=write
case "${1:-}" in
    "") ;;
    --check) mode=check ;;
    *) fail "usage: $0 [--check]" ;;
esac

# ---------------------------------------------------------------------------
# jextract

resolve_jextract() {
    if [[ -n "${JEXTRACT:-}" ]]; then
        printf '%s' "${JEXTRACT}"
        return
    fi

    local key
    case "$(uname -s)-$(uname -m)" in
        Darwin-arm64)  key=MACOS_AARCH64 ;;
        Linux-x86_64)  key=LINUX_AMD64 ;;
        *) fail "no pinned jextract for $(uname -s)-$(uname -m); set JEXTRACT" ;;
    esac

    local url expected archive dir
    url="$(prop "JEXTRACT_${key}_URL")"
    expected="$(prop "JEXTRACT_${key}_SHA256")"
    archive="${WORK}/${url##*/}"
    dir="${WORK}/jextract-$(prop JEXTRACT_VERSION)-${key}"

    if [[ ! -x "${dir}/bin/jextract" ]]; then
        mkdir -p "${WORK}"
        log "Downloading ${url}"
        curl --fail --location --silent --show-error \
            --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --connect-timeout 20 --retry 3 --retry-delay 5 --retry-connrefused \
            -o "${archive}" "${url}"
        [[ "$(sha256_of "${archive}")" == "${expected}" ]] || {
            rm -f "${archive}"
            fail "${archive##*/} does not match the pinned SHA-256"
        }
        rm -rf "${dir}"
        mkdir -p "${dir}"
        tar -xzf "${archive}" -C "${dir}" --strip-components=1
        rm -f "${archive}"
    fi
    printf '%s' "${dir}/bin/jextract"
}

# ---------------------------------------------------------------------------
# Headers, prepared from the authenticated archives

extract() {
    local lib="$1" dest="$2" key archive
    key="$(printf '%s' "${lib}" | tr '[:lower:]' '[:upper:]')"
    archive="${SOURCES_DIR}/$(prop "${key}_ARCHIVE")"
    rm -rf "${dest}"
    mkdir -p "${dest}"
    tar -xf "${archive}" -C "${dest}" --strip-components=1
}

prepare_headers() {
    local headers="${WORK}/headers"
    rm -rf "${headers}"
    mkdir -p "${headers}"

    log "Preparing gmp.h"
    extract gmp "${headers}/gmp-src"
    # gmp.h is produced by configure. Its content is the same on every LP64
    # platform apart from the compiler strings, which are not bound.
    (cd "${headers}/gmp-src" && ./configure --disable-cxx --disable-static >/dev/null)
    mkdir -p "${headers}/gmp"
    cp "${headers}/gmp-src/gmp.h" "${headers}/gmp/gmp.h"

    log "Preparing libsecp256k1 headers"
    extract secp256k1 "${headers}/secp256k1-src"
    cp -R "${headers}/secp256k1-src/include" "${headers}/secp256k1"

    log "Preparing libsodium headers"
    extract sodium "${headers}/sodium-src"
    # configure generates sodium/version.h.
    (cd "${headers}/sodium-src" && ./configure --disable-dependency-tracking >/dev/null)
    cp -R "${headers}/sodium-src/src/libsodium/include" "${headers}/sodium"
    rm -f "${headers}/sodium/Makefile"*
}

# ---------------------------------------------------------------------------

generate() {
    local jextract="$1" out_root="$2"

    for entry in "${BINDINGS[@]}"; do
        IFS='|' read -r name _module package header include <<< "${entry}"
        local args="${WORK}/${name}.args"
        # jextract argument files have no comment syntax.
        sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "${BINDINGS_DIR}/${name}.args" > "${args}"

        log "Generating ${name}"
        local out="${out_root}/${name}"
        rm -rf "${out}"
        mkdir -p "${out}"
        # The macOS SDK headers trigger clang nullability warnings that have no
        # effect on the bindings; every other diagnostic is shown.
        "${jextract}" --output "${out}" -I "${WORK}/headers/${include}" "@${args}" "${header}" 2>&1 \
            | { grep -v 'pointer is missing a nullability type specifier' || true; } >&2
        [[ -d "${out}/${package}" ]] || fail "${name}: jextract produced no ${package}"
    done
}

collect() {
    # Merges per-binding outputs into one tree per module source root.
    local out_root="$1" merged="$2"
    rm -rf "${merged}"
    for entry in "${BINDINGS[@]}"; do
        IFS='|' read -r name module package _header _include <<< "${entry}"
        mkdir -p "${merged}/${module}/${package}"
        cp "${out_root}/${name}/${package}/"*.java "${merged}/${module}/${package}/"
    done
}

main() {
    "${NATIVES_DIR}/build-natives.sh" fetch

    local jextract
    jextract="$(resolve_jextract)"
    "${jextract}" --version 2>&1 | grep -q '^jextract 25' \
        || fail "${jextract} is not jextract 25"

    prepare_headers
    generate "${jextract}" "${WORK}/out"
    collect "${WORK}/out" "${WORK}/merged"

    local differences=0
    for entry in "${BINDINGS[@]}"; do
        IFS='|' read -r _name module package _header _include <<< "${entry}"
        local target="${REPO_DIR}/${module}/${package}" fresh="${WORK}/merged/${module}/${package}"

        if [[ "${mode}" == check ]]; then
            if ! diff -r -q "${fresh}" "${target}" >&2; then
                differences=1
            fi
        else
            # The bindings package holds generated files only.
            mkdir -p "${target}"
            find "${target}" -maxdepth 1 -name '*.java' -delete
            cp "${fresh}/"*.java "${target}/"
        fi
    done

    if [[ "${mode}" == check ]]; then
        [[ "${differences}" == 0 ]] || fail "committed bindings differ from generate-bindings.sh output"
        log "Bindings match the pinned headers"
    else
        log "Bindings regenerated"
    fi
}

main
