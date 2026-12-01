# Anvil natives

Prebuilt native libraries for the Anvil modules that call C code through the
Java Foreign Function and Memory API. Each library is a separate Maven artifact
with its own license:

| Artifact | Library | Used by | License |
| --- | --- | --- | --- |
| `org.exploit.anvil:natives-gmp` | GMP 6.3.0 | `bigint` and everything above it | LGPL-3.0-or-later OR GPL-2.0-or-later |
| `org.exploit.anvil:natives-secp256k1` | libsecp256k1 0.8.0 | `ecc-secp256k1` | MIT |
| `org.exploit.anvil:natives-sodium` | libsodium 1.0.22 | `ecc-ed25519`, `xchacha20-poly1305` | ISC |

The artifacts have their own version (currently `1.0.0`), independent of the
Anvil modules. A new version is needed only when a library, a build option or
the platform set changes.

## Using them

The main jar contains every platform. The Anvil BOM aligns the version:

```groovy
dependencies {
    implementation platform("org.exploit.anvil:bom:<anvil version>")

    runtimeOnly "org.exploit.anvil:natives-gmp"
    runtimeOnly "org.exploit.anvil:natives-secp256k1"
    runtimeOnly "org.exploit.anvil:natives-sodium"
}
```

To ship a single platform, use its classifier instead, for example
`runtimeOnly "org.exploit.anvil:natives-gmp:1.0.0:linux-amd64"`.

The Anvil modules do not depend on these artifacts: adding them is your
decision, including the license obligations of GMP. Without them the loaders
fall back to the system library (`System.loadLibrary`).

| Platform | Built on | Minimum runtime |
| --- | --- | --- |
| `linux-amd64` | manylinux_2_28 (AlmaLinux 8, GCC 14) | glibc 2.28 |
| `linux-aarch64` | manylinux_2_28 (AlmaLinux 8, GCC 14) | glibc 2.28, ARMv8.0 |
| `macos-aarch64` | macOS, Apple clang | macOS 11 |
| `macos-amd64` | macOS, Apple clang (cross-built on Apple silicon) | macOS 11 |

Windows is not supported. The GMP bindings in `bigint` treat C `long` as 64 bits;
on Windows it is 32 bits, so `bigint` cannot initialize there whatever native
library is supplied. Windows natives would only be useful after those bindings
become LLP64-aware; CI can then build them on a `windows-latest` runner with
MSYS2, without a Windows machine.

## What is in an artifact

```
natives-<lib>-<version>.jar
├── natives/<platform>/lib<lib>.{so,dylib}          one per platform
├── META-INF/natives/<lib>/BUILDINFO-<platform>.properties
├── META-INF/licenses/<lib>/                         upstream license files
└── META-INF/NOTICE
natives-<lib>-<version>-<platform>.jar                the same, one platform
natives-<lib>-<version>-sources.jar                   upstream archive + build scripts
natives-<lib>-<version>-javadoc.jar                   NOTICE + this README
```

`BUILDINFO-<platform>.properties` records the upstream version, archive
SHA-256, configure/CMake options, compiler, the upstream tests that passed and
the SHA-256 of the binary.

## Build configuration

All three libraries are built from the unmodified upstream release as shared
libraries without static archives, stripped, with upstream compiler flags.

**GMP** — `--enable-shared --disable-static --disable-cxx --with-pic`. GMP
normally tunes itself for the build machine's CPU, which can produce
instructions older CPUs do not have. x86-64 builds therefore use
`--enable-fat` (all kernels, chosen at run time by CPUID); other targets get an
explicit generic `--build`/`--host` triplet (baseline ARMv8 assembly). The
`mpn_sec_*` and `mpz_powm_sec` functions behind Anvil's constant-time paths
(`FixedWidthArithmetic` and the secure `BigInt` operations) are constant-time
in every one of these configurations.

**libsecp256k1** — CMake, `Release`, experimental options off, assembly `AUTO`.
Modules: `ecdh`, `recovery`, `extrakeys`, `schnorrsig` (BIP340/Taproot),
`musig`, `ellswift`, `silentpayments` — every non-experimental module.
Anvil itself uses `recovery`, `extrakeys` and `schnorrsig`; the others keep the
bundle a superset of the previous `tss4j-natives` builds. `recovery` is off
upstream by default, so it is enabled explicitly.

**libsodium** — `--disable-minimal` (required for `crypto_core_ed25519_*` and
`crypto_scalarmult_ed25519_*noclamp`), without `--enable-opt`, which would tune
for the build CPU. libsodium selects SIMD implementations at run time.

On Linux every library is linked with `-z relro -z now -z noexecstack`.

## Checks

`build-natives.sh build <platform>` fails unless all of these pass:

- The source archive matches the SHA-256 pinned in `libraries.properties`.
- Upstream test suites: GMP `make check`, libsecp256k1 `ctest` (unit and
  exhaustive tests), libsodium `make check`. On Linux, libsecp256k1's
  `ctime_tests` also run under Valgrind to check that secret-dependent code
  paths are constant-time.
- Every symbol resolved by Anvil's jextract bindings is exported, plus the entry
  point of every enabled libsecp256k1 module.
- Linux: correct ELF machine, no dependency beyond libc/libm/libpthread/libdl,
  no symbol version newer than `GLIBC_2.28`, non-executable stack, RELRO,
  `BIND_NOW`, no text relocations, no debug sections.
- macOS: correct single architecture, no dependency beyond `libSystem`,
  install name `@rpath/lib<lib>.dylib`, minimum macOS 11, valid ad-hoc signature.

`./gradlew -p natives check` then verifies every staged platform against
`libraries.properties`: version, source SHA-256, binary SHA-256 and identical
license files across platforms. Packaging and publication depend on it. CI also
runs the full Anvil test suite against the packaged artifacts on each platform.

## Java bindings

The `bindings` packages of `bigint`, `ecc-secp256k1`, `ecc-ed25519` and
`xchacha20-poly1305` are generated by jextract from the headers of the same
pinned releases, so they always describe the libraries that are shipped.

| Binding class | Arguments | Header |
| --- | --- | --- |
| `org.exploit.bigint.gmp.bindings.gmp_h` | `bindings/gmp.args` | `gmp.h` |
| `org.exploit.ecc.secp256k1.bindings.secp256k1_all_h` | `bindings/secp256k1.args` | `bindings/secp256k1_all.h` |
| `org.exploit.sodium.bindings.ed25519_only_h` | `bindings/ed25519.args` | `sodium.h` |
| `org.exploit.sodium.bindings.xchacha20poly1305_h` | `bindings/xchacha20poly1305.args` | `sodium.h` |

Each `.args` file lists exactly the functions, constants, structs and typedefs
Anvil uses; nothing else is generated. To use another C function, add an
`--include-function` line and regenerate:

```bash
natives/generate-bindings.sh
```

The script authenticates the source archives, prepares the headers (running
`configure` for `gmp.h` and libsodium's `version.h`), downloads the jextract
build pinned in `libraries.properties` unless `JEXTRACT` names one, and
replaces the generated files. Never edit them by hand: CI runs
`natives/generate-bindings.sh --check`, which fails when the committed files
differ from the generator output. Output is identical on macOS and Linux.

The bindings assume 64-bit C `long` (LP64). Windows support needs bindings
generated on Windows as well.

## Building

Requirements: Bash, curl, a C toolchain; CMake on macOS (Xcode command line
tools plus `cmake`); Docker for Linux platforms.

```bash
natives/build-natives.sh fetch
```

```bash
natives/build-natives.sh build macos-aarch64
```

```bash
natives/build-natives.sh build macos-amd64
```

```bash
natives/build-linux-in-docker.sh linux-aarch64
```

```bash
natives/build-linux-in-docker.sh linux-amd64
```

Outputs go to `natives/build/stage/<platform>/`; build logs and work trees stay
under `natives/build/`. A Linux build on a host of the other architecture runs
under emulation and is several times slower. The `Natives` GitHub workflow
builds all four platforms natively.

## Testing Anvil against a build

```bash
./gradlew -p natives publishAllToStagingRepository
```

```bash
./gradlew test -PanvilNativesRepo=natives/build/gradle/repos/staging
```

For a partial local build, add `-PnativesPlatforms=macos-aarch64` (comma
separated) to the first command. Release tasks refuse partial builds.

## Publishing

Releases are signed and uploaded from a local machine; the signing key never
goes to CI. The `Natives` workflow builds and checks the binaries, and its
`natives-stage-<platform>` artifacts are what gets published.

1. Pick a green `Natives` run of the commit to release and download its four
   `natives-stage-<platform>` artifacts (the web UI, or
   `gh run download <run-id> --pattern 'natives-stage-*' --dir natives/build/stage-download`).
2. Move each into `natives/build/stage/<platform>/`, so that for example
   `natives/build/stage/linux-amd64/libgmp.so` exists.
3. Fetch the sources, then check and inspect the signed bundle:

   ```bash
   natives/build-natives.sh fetch
   ```

   ```bash
   ./gradlew -p natives check zipBundleForUpload
   ```

4. Upload it:

   ```bash
   ./gradlew -p natives publishAllToMavenCentralPortal
   ```

Signing and upload read `signingKey`, `signingPassword` and
`centralMavenToken` from `~/.gradle/gradle.properties`. The upload is
`USER_MANAGED`: release it in the Central Portal after checking it.

A published version cannot be replaced. Bump `nativesVersion` (default in
`build.gradle`, or `-PnativesVersion=`) for any change, and `anvilNativesVersion`
in the root `build.gradle` to match.

## Updating a library

1. Download the new release and its signature; verify the signature with the
   upstream key (GMP: GPG `.sig`; libsodium: minisign; libsecp256k1: the signed
   git tag, then check that the GitHub archive equals the tag tree).
2. Read the upstream changelog for removed symbols or changed defaults.
3. Update version, archive, URL, mirrors and SHA-256 in `libraries.properties`,
   and the provenance comment at its top.
4. Regenerate the bindings with `natives/generate-bindings.sh` and review the diff.
5. Build every platform, run the Anvil tests against the result, bump
   `nativesVersion`, publish.

The manylinux images are pinned by digest in `build-linux-in-docker.sh`;
update them the same deliberate way.

## Troubleshooting

| Symptom | Where to look |
| --- | --- |
| `every download source failed` | The upstream site and every mirror in `libraries.properties` were unreachable (gmplib.org has repeatedly timed out from GitHub runners). Retry, or add another mirror; its archive must still match the pinned SHA-256. |
| `SHA-256 ... does not match pinned` | The download differs from the authenticated archive. Do not update the hash without verifying the upstream signature. |
| `missing exported symbols` | A module flag was dropped or upstream removed a function that a binding lists. Check the build flags in `build-natives.sh` and the `bindings/*.args` entry, then regenerate the bindings. |
| `committed bindings differ` | A binding was edited by hand, an `.args` file or a pinned version changed without regenerating. Run `natives/generate-bindings.sh` and commit the result. |
| `requires GLIBC_x > 2.28` | The Linux build ran outside the manylinux container. |
| `Staged natives are not consistent` | Platforms were built from different versions or a staged binary changed after its build. Rebuild the named platform. |
| `UnsatisfiedLinkError` at run time | The loader message lists the bundled and system attempts (`LibGMP`, `LibSecp256k1`, `LibSodium`). Check that the artifact for the platform is on the class path and that `--enable-native-access` is set. |
