# Threat model for Anvil

---

## 1. System overview

Anvil supports four threshold protocols for custody, payments, and distributed signing.

### 1.1 Protocol implementations

**FROST (Flexible Round-Optimized Schnorr Threshold Signatures)**

- RFC 9591 compliant, two-round Schnorr threshold signing.
- Supported ciphersuites are FROST(Ed25519, SHA-512), FROST(secp256k1, SHA-256), and FROST(P-256, SHA-256).
- The Bitcoin variants use secp256k1 for BIP-340 Schnorr and BIP-341 Taproot key-path spending.
- Nonce generation hedges against weak randomness with `H3(random_bytes(32) ‖ SerializeScalar(sk_i))`.

**GG20 (Gennaro and Goldfeder, 2020)**

- One-round online threshold ECDSA with identifiable abort.
- Hardened with zero-knowledge proofs from CGGMP21/24.
- Paillier-based multiplicative-to-additive (MtA) sub-protocol.
- Supported curves: secp256k1, secp256r1 (P-256).

**Verifiable Threshold ElGamal Decryption**

- ElGamal KEM encryption is non-interactive. Threshold decryption uses Lagrange interpolation.
- Each participant produces a partial decrypt `dᵢ = [skᵢ]R` with a DLEQ proof.
- The coordinator verifies all DLEQ proofs before combining shares. On failure, it stops and reports the participant's index.
- Supported curves: secp256k1, secp256r1 (P-256).
- Key derivation uses HKDF-SHA-384 with domain separation. Symmetric encryption uses AES-256-GCM or ChaCha20-Poly1305.

**Threshold ML-DSA**

- Uses replicated secret sharing to produce ML-DSA-compatible signatures in three rounds.
- Supports fresh key generation, distributed key generation, and splitting an existing ML-DSA key.
- Key shares, unreleased signing masks, and private subset seeds require confidentiality. [Threshold ML-DSA security model](t-mldsa/SECURITY.md)

### 1.2 Deployment context

- Native-backed primitives use the Foreign Function and Memory (FFM) API in Java 25.
- Native libraries are built by the [natives pipeline](natives/README.md) and distributed as `org.exploit.anvil:natives-gmp`, `natives-secp256k1` and `natives-sodium` JAR resources under `natives/{os}-{arch}/`.
- Native loaders prefer bundled natives artifacts and fall back to system libraries only when the bundled artifact for the current platform is unavailable.
- Enable native access for modules that use native code. For unnamed modules, use `--enable-native-access=ALL-UNNAMED`.
- Participants are distributed across independent trust domains.
- Communication channels are authenticated and reliable. Threshold ML-DSA DKG also requires confidential delivery of subset seeds.
- Anvil selects a shared CSPRNG at startup or on first use. Prefer an HSM-backed `SecureRandom` and configure it before first use. APIs that accept a `SecureRandom` use the supplied instance. [Random source configuration](util/README.md)
- Threshold configuration: t-of-n where t ≥ 2.
- Target security level: 128-bit (secp256k1, P-256, Ed25519).

---

## 2. Assets

| Asset                                              | Description                                                           | Confidentiality | Integrity | Availability     |
|----------------------------------------------------|-----------------------------------------------------------------------|-----------------|-----------|------------------|
| Group signing key s                                | Shamir-shared across participants; never reconstructed in production  | CRITICAL        | CRITICAL  | HIGH             |
| Key shares `x_i`                                     | Per-participant secret share of s                                     | CRITICAL        | CRITICAL  | HIGH             |
| ECIES key shares `sk_i`                              | Per-participant share of the ECIES master decryption key              | CRITICAL        | CRITICAL  | HIGH             |
| Signing nonces (`d_i`, `e_i` / `k_i`, γ_i)               | Ephemeral per-session secrets                                         | CRITICAL        | CRITICAL  | N/A (single-use) |
| Paillier private keys (p, q)                       | Per-participant; used in MtA homomorphic operations (GG20 only)       | CRITICAL        | CRITICAL  | HIGH             |
| Partial decrypts `d_i = [sk_i]R`                   | Per-participant ECIES decryption outputs                              | LOW             | CRITICAL  | HIGH             |
| Partial signatures / signature shares              | Per-participant outputs of round two                                  | LOW             | CRITICAL  | HIGH             |
| Final aggregate signature (R, z)                   | Public output                                                         | PUBLIC          | CRITICAL  | HIGH             |
| Group public key PK                                | Public; used for verification                                         | PUBLIC          | CRITICAL  | HIGH             |
| ZK proof auxiliary data (Ring-Pedersen parameters) | Used in range proofs and factor proofs (GG20 only)                    | LOW             | CRITICAL  | HIGH             |
| Session context / AAD                              | Binds FROST/GG20 operations to a specific session; prevents replay    | LOW             | CRITICAL  | HIGH             |
| Native library artifacts                           | GMP, secp256k1, libsodium binaries loaded through Java 25 FFM         | PUBLIC          | CRITICAL  | HIGH             |

---

## 3. Trust model and assumptions

### 3.1 Adversary model

- **Dishonest majority not tolerated.** Security holds if strictly fewer than t participants are corrupted.
- A corrupted coordinator (FROST) or a corrupted participant (GG20, ECIES) cannot compromise the signing or decryption key on their own.
- The adversary is computationally bounded. FROST, GG20, and ECIES rely on discrete logarithm hardness. In GG20, security of the Paillier computations additionally relies on the hardness of factoring. Threshold ML-DSA relies on module lattice assumptions documented in the [module security model](t-mldsa/SECURITY.md).
- The adversary controls corrupted participants. They can collude and deviate from the protocol, including by sending malformed messages.

### 3.2 Network assumptions

- Authenticated channels between all participants (attacker cannot impersonate).
- Reliable delivery (attacker cannot selectively drop messages without detection).
- Use confidential point-to-point channels for Threshold ML-DSA DKG subset seeds. Broadcasts require consistent authenticated delivery.

### 3.3 Cryptographic assumptions

| Assumption                       | Protocol                                        | Basis                                |
|----------------------------------|-------------------------------------------------|--------------------------------------|
| Discrete Logarithm Problem (DLP) | FROST, GG20, ECIES                              | secp256k1, P-256, Ed25519            |
| Random Oracle Model              | FROST (H1 through H5), GG20 (Fiat-Shamir), ECIES (HKDF) | SHA-512, SHA-256, SHA-384            |
| Decisional Composite Residuosity | GG20                                            | Paillier encryption                  |
| Strong RSA                       | GG20                                            | Ring-Pedersen commitments            |
| Computational Diffie-Hellman     | GG20, ECIES                                     | MtA EC-binding proof; DLEQ soundness |

---

## 4. Threat catalog

### 4.1 Key extraction attacks

#### T-4.1.1. Nonce reuse (FROST)

- **Attack.** If a participant reuses a nonce pair (`d_i`, `e_i`) across two signing sessions, an attacker can algebraically recover `x_i`.
- **Mitigation.** Nonce derivation uses `H3(random_bytes(32) ‖ SerializeScalar(sk_i))` per RFC 9591 §4.1. It mixes fresh entropy with the secret key to hedge against weak randomness. The integrating app binds each nonce pair to a unique operation ID.
- **Residual risk.** Negligible (2⁻¹²⁸) assuming CSPRNG provides at least 128 bits of entropy per call and no more than 2⁶⁴ signatures are produced per participant.

#### T-4.1.2. BitForge and malicious Paillier moduli (GG20)

- **Attack (CVE-2023-33241).** A malicious participant constructs a Paillier modulus N with small prime factors. Through repeated MtA signing sessions, the attacker extracts other participants' key shares via CRT-based recovery. Full key extraction in as few as 16 signatures.
- **Mitigation**
    - **Paillier-Blum Modulus Proof** validates N = p·q where p ≡ q ≡ 3 (mod 4), with Jacobi symbol verification J(w, N) = −1 (addresses CVE-2025-66016).
        - 80 fourth-root rounds bound the Blum-structure soundness error by 2⁻⁸⁰, matching the common Π_mod parameter.
        - The verifier rejects N with a prime factor below 2¹⁶. Each of the 8 N-th root rounds then fails a modulus with gcd(N, φ(N)) ≠ 1 with probability above 1 − 2⁻¹⁶, which bounds that error by 2⁻¹²⁸ (GRSB19).
    - **No Small Factors Proof** (CGGMP21 §C.5) proves p, q > 2²⁵⁶, parameterized with ℓ = 256 bits.
    - Both proofs verified before any MtA computation proceeds.
- **Residual risk.** Negligible under Strong RSA assumption and correct proof verification.

#### T-4.1.3. Alpha-Rays and MtA range proofs (GG20)

- **Attack.** Attacker selects adversarial `k_i` values near N in MtA, causing information leakage about peer shares through the range proof gap.
- **Mitigation**
    - Range proof with β-parameter q² on prover side, verified against q³ bound.
    - In the MtAwc LAGRANGE path, the respondent proves that `b_j` corresponds to the discrete logarithm of `W_j = [λ_j]Y_j`. The proof checks `G·s₁ = V_ec + [e]W_j`.
    - The verifier requires a Paillier modulus of at least `q⁸`.
- **Residual risk.** Low. The full Π_{aff-g} proof in CGGMP21 provides tighter binding. The EC check provides equivalent security for the LAGRANGE path.

#### T-4.1.4. Forgery with presignatures and raw signing (GG20)

- **Attack (CVE-2025-66017).** When presignatures (precomputed R) are combined with raw signing, an attacker who knows R can craft a substitute hash h' and transform the resulting signature into a valid signature for an arbitrary message.
- **Mitigation.** Architecture does not use presignatures. All signing sessions execute the full interactive protocol where R is computed fresh. API does not expose a presignature mode.
- **Residual risk.** None: attack vector does not exist in current architecture.

#### T-4.1.5. Invalid DLEQ proof in partial decryption (ECIES)

- **Attack.** Malicious participant submits a crafted `dᵢ = [skᵢ']R` with a forged or omitted DLEQ proof, biasing the reconstructed shared secret S and either corrupting decryption or leaking information about honest shares via the Lagrange combination.
- **Mitigation.** Coordinator verifies DLEQ proof for every partial decrypt before combining: checks `[r]G = A₁ + [e]Yᵢ` and `[r]R = A₂ + [e]dᵢ` with a Fiat-Shamir challenge. Any failure raises `IdentifiableAbortException(idx)`. `Yᵢ` must be derived from DKG transcript, not from the incoming message.
- **Residual risk.** Negligible under DLP assumption. Dependent on correct `Yᵢ` sourcing: see operational recommendations.

### 4.2 Signature forgery attacks

#### T-4.2.1. Share substitution in MtA (GG20)

- **Attack.** Malicious respondent in MtAwc substitutes an arbitrary value for `b_j` instead of their true Lagrange-weighted share `w_j` = λ_j · `x_j`. Without EC-point binding, the initiator cannot detect this substitution.
- **Mitigation.** The respondent proof includes the EC commitment `V_ec = [α]G`. The verifier checks `[s₁]G = V_ec + [e]W_j` with `W_j = [λ_j]Y_j` computed independently from group data established during DKG. The equation proves knowledge of the discrete logarithm of `W_j`.
- **Residual risk.** Negligible under CDH assumption.

#### T-4.2.2. Rogue commitment in FROST

- **Attack.** Malicious participant crafts commitment (`D_i`, `E_i`) as a function of other participants' commitments to bias the aggregate nonce R, potentially enabling forgery.
- **Mitigation.** FROST computes each participant's binding factor as `ρ_i = H1(group_pk ‖ H4(msg) ‖ H5(commitment_list) ‖ SerializeScalar(i))` (RFC 9591 §4.4). It hashes the sorted commitment list before deriving the factors. This prevents adaptive commitment selection.
- **Residual risk.** None under Random Oracle Model.

### 4.3 Denial of service and protocol disruption

#### T-4.3.1. Malformed signature shares

- **Attack.** Corrupted participant produces invalid signature share to cause signature verification failure.
- **Mitigation**
    - **FROST.** Coordinator verifies each signature share via `verify_signature_share` (RFC 9591 §5.3): [z_i]G = `comm_share_i` + [c·λ_i]Y_i.
    - **GG20.** Identifiable abort via delta/sigma commitment verification and Lagrange product consistency check (`assertLambdaProductMatchesDelta`).
- **Residual risk.** DoS is possible (misbehaving participant identified and excluded), but no security compromise.

#### T-4.3.2. GAMMA MtA response manipulation (GG20)

- **Attack.** A malicious respondent in MtA(k, γ) sends `c_j = Enc(0)` instead of the correctly computed ciphertext. The initiator computes an incorrect α and produces an invalid signature.
- **Mitigation.** By design per GG20: γ is ephemeral and MtA(k, γ) does not require MtAwc. Invalid response detected at signature aggregation via delta consistency check. Misbehaving participant identified through identifiable abort.
- **Residual risk.** Limited to denial of service.

#### T-4.3.3. Invalid partial decrypt in ECIES

- **Attack.** A malicious participant submits a partial decrypt with an invalid DLEQ proof to stop decryption without revealing their key share.
- **Mitigation.** Identifiable abort: `IdentifiableAbortException` exposes the participant index. Coordinator can retry with a different quorum excluding the identified participant.
- **Residual risk.** A corrupted participant can cause denial of service in a threshold-1-of-n setup. Quorum redundancy (n > t) helps preserve availability.

### 4.4 Side-channel attacks

#### T-4.4.1. Timing leakage on secret operations

- **Attack.** Timing observations of variable-time arithmetic may reveal information about key material or nonces.
- **Mitigation**
    - P-256 point multiplication uses a fixed number of windows and scans every table entry at each selection. Complete addition formulas support doubling, inverse points, and infinity. Point normalization uses fixed-width field arithmetic. [P-256 point operations](ecc-p256/src/main/java/org/exploit/ecc/p256/point/P256PointOps.java)
    - P-256 key generation samples 32-byte scalars. ECDSA signing uses fixed-width arithmetic modulo the group order for nonce inversion, signature computation, and low-S selection. [Scalar sampling](ecc-p256/src/main/java/org/exploit/ecc/p256/field/P256Scalar.java#L10) · [ECDSA signing](ecc-p256/src/main/java/org/exploit/ecc/p256/signer/AbstractP256ECDSASignerSupport.java#L53)
    - Conversion from `BigInt` to a P-256 scalar uses a fixed working width for inputs up to 768 bits with a public modulus. Larger inputs use a width derived from their limb count. [Fixed-width residue conversion](bigint/src/main/java/org/exploit/bigint/FixedWidthArithmetic.java)
    - The built-in FROST ciphersuites encode secret shares to 32 bytes and reduce `H3` output at a fixed width. Proof of possession, Lagrange-weighted shares, and signature shares use fixed-width arithmetic, including the BIP-340 and Taproot signing variants. [FROST nonce and proof preparation](t-schnorr/src/main/java/org/exploit/tss/frost/preprocessor/FrostPreProcessor.java#L24) · [Lagrange-weighted shares](t-schnorr/src/main/java/org/exploit/tss/frost/util/Polynomials.java#L11) · [FROST signature shares](t-schnorr/src/main/java/org/exploit/tss/frost/signature/FrostPartialSignatureClient.java#L55)
    - FROST computes commitments from secret scalars with generator multiplication. Ed25519 and secp256k1 feed fixed-width residues to their native generator multiplication routines and mask zero-scalar results to the identity. [Ed25519 generator multiplication](ecc-ed25519/src/main/java/org/exploit/ecc/ed25519/Ed25519.java#L81) · [secp256k1 generator multiplication](ecc-secp256k1/src/main/java/org/exploit/ecc/secp256k1/point/Secp256k1PointOps.java#L60)
    - Paillier proofs use timing-resistant GMP exponentiation and modular multiplication for secret inputs. The factor prover uses a public exponent width and selects the base without branching on the sign of the mask. [Factor proof](paillier/src/main/java/org/exploit/crypto/paillier/zk/prover/NoSmallFactorProver.java)
    - GG20 uses the timing-resistant secp256k1 generator routine for commitments made with the standard generator. [Generator multiplication](ecc-secp256k1/src/main/java/org/exploit/ecc/secp256k1/point/Secp256k1PointOps.java)
    - Threshold ML-DSA uses fixed-width polynomial arithmetic and a fixed-work hyperball sampler. Round three evaluates every candidate before disclosing the protocol's rejection flags. Key import scans fixed-width Gaussian tables and selects the first accepted sample after a fixed number of draws. [Threshold ML-DSA timing scope](t-mldsa/SECURITY.md#timing-of-secret-operations)
    - Plain ML-DSA uses fixed-width arithmetic and evaluates all candidate bounds before branching on acceptance. [Plain ML-DSA timing scope](t-mldsa/SECURITY.md#plain-ml-dsa)
- **Residual risk**
    - P-256 scalar sampling can retry. ECDSA also retries when `r` or `s` is zero.
    - GMP's timing protections apply to operands of the same width. Paillier sampling can retry. Paillier decryption uses variable-time division and reduction, and BiPrime computes the secret group order using variable-time arithmetic. [Paillier decryption](paillier/src/main/java/org/exploit/crypto/paillier/Paillier.java) · [BiPrime generation](paillier/src/main/java/org/exploit/crypto/paillier/zk/prover/BiPrimeProver.java)
    - General secp256k1 point multiplication calls the variable-time public-key tweak routine. FROST uses this routine with public scalars in verification and aggregation. [secp256k1 point multiplication](ecc-secp256k1/src/main/java/org/exploit/ecc/secp256k1/point/Secp256k1PointOps.java) · [libsecp256k1 tweak multiplication](https://github.com/bitcoin-core/secp256k1/blob/v0.6.0/src/eckey_impl.h#L73)
    - Threshold ECIES also uses size-dependent `BigInt` multiplication and general modular reduction when it computes a Lagrange-weighted key share. [Threshold ECIES scalar arithmetic](t-ecies/src/main/java/org/exploit/ecies/util/Polynomials.java#L11)
    - The ML-DSA timing review covers Java control flow and memory indices. Plain signing draws fresh randomness from the configured CSPRNG by default. The number of attempts remains observable. Fine-grained timing on the deployed JVM and platform requires separate validation.

#### T-4.4.2. Native library substitution and FFM boundary abuse

- **Attack.** An attacker can influence library selection or tamper with bundled native resources. An ABI or signature mismatch across the Java 25 FFM boundary can also expose an attack surface.
- **Mitigation**
    - Native libraries are built from unmodified upstream releases whose signatures were verified before their SHA-256 digests were pinned; every build re-checks the digests, runs the upstream test suites (including libsecp256k1 constant-time checks under Valgrind on Linux) and verifies exported symbols, dependencies and hardening flags. [Natives pipeline](natives/README.md)
    - Runtime loading prefers bundled `natives-*` artifacts. Allow system library fallback only if operators trust the host library path and the bundled artifact is absent.
    - Protect the app classpath and module path from untrusted writes.
    - FFM downcall bindings are generated by jextract from the headers of the same pinned releases and contain only the functions Anvil calls; CI fails when the committed bindings differ from the generator output.
    - Deployments record the resolved native library name/path at startup for auditability.
- **Residual risk.** Medium operational risk. Native artifact integrity, classpath integrity, and runtime flags are deployment responsibilities.

## 5. Zero-knowledge proof inventory

### 5.1 GG20 proof suite

| Proof                                                | Purpose                                                      | Generator                          | Verifier                           | Security Property                                                         |
|------------------------------------------------------|--------------------------------------------------------------|------------------------------------|------------------------------------|---------------------------------------------------------------------------|
| Paillier-Blum Modulus (Π_{mod})                      | N = p·q with p ≡ q ≡ 3 (mod 4) and gcd(N, φ(N)) = 1           | `BiPrimeProver`                    | `BiPrimeVerifier`                  | Soundness error 2⁻⁸⁰ for the Blum structure and 2⁻¹²⁸ for gcd(N, φ(N)) = 1 |
| No Small Factors (Π_{fac})                           | p, q have no small prime factors under CGGMP parameters      | `NoSmallFactorProver`              | `NoSmallFactorVerifier`            | Prevents BitForge-class key extraction via MtA                            |
| Paillier Range Proof (Π_{range})                     | MtA plaintext witness is in the allowed protocol range       | `PaillierRangeProver`              | `PaillierRangeVerifier`            | Prevents over-sized MtA inputs; binds to exact ciphertext                 |
| Paillier Respondent Proof (Π_{resp}) with EC binding | Correct MtA homomorphic evaluation and `b_j = dlog(W_j)`    | `PaillierRespondentProver`         | `PaillierRespondentVerifier`       | Prevents share substitution; binds ciphertext to EC public key            |

### 5.2 ECIES and threshold decryption proof suite

| Proof                | Purpose                                                                                 | Generator                     | Verifier                      | Security Property                                                |
|----------------------|-----------------------------------------------------------------------------------------|-------------------------------|-------------------------------|------------------------------------------------------------------|
| DLEQ Proof           | Proves dᵢ = [skᵢ]R and Yᵢ = [skᵢ]G (same skᵢ) without revealing skᵢ                     | `DleqProver`                  | `DleqVerifier`                | Soundness under DLP; prevents invalid partial decrypt submission |
| Chaum-Pedersen Proof | Proves knowledge of x such that T = [x]G + [t]H (used in ZK setup / commitment binding) | `ChaumPedersenProver`         | `ChaumPedersenVerifier`       | Sigma protocol with Fiat-Shamir; soundness under DLP             |

### 5.3 FROST hash functions (RFC 9591)

| Function | Ed25519 Instantiation                             | secp256k1 / P-256 Instantiation   | Purpose                                    |
|----------|---------------------------------------------------|-----------------------------------|--------------------------------------------|
| H1       | SHA-512(ctx ‖ "rho" ‖ m) mod q                    | hash_to_field(m, DST=ctx‖"rho")   | Binding factor derivation                  |
| H2       | SHA-512(m) mod q (RFC 8032 compatibility requires omitting domain separation) | hash_to_field(m, DST=ctx‖"chal")  | Signature challenge                        |
| H3       | SHA-512(ctx ‖ "nonce" ‖ m) mod q                  | hash_to_field(m, DST=ctx‖"nonce") | Hedged nonce generation                    |
| H4       | `SHA-512(ctx ‖ "msg" ‖ m)`                        | `SHA-256(ctx ‖ "msg" ‖ m)`        | Message pre-hashing for binding factor     |
| H5       | SHA-512(ctx ‖ "com" ‖ m)                          | SHA-256(ctx ‖ "com" ‖ m)          | Commitment list hashing for binding factor |

---

## 6. Known vulnerabilities addressed

| CVE / Reference                   | Description                                                         | Status    | Mitigation                                                   |
|-----------------------------------|---------------------------------------------------------------------|-----------|--------------------------------------------------------------|
| CVE-2023-33241 (BitForge)         | GG18/GG20 Paillier key with small factors enables key extraction    | MITIGATED | Π_{mod} + Π_{fac} proofs                                     |
| CVE-2025-66016                    | Missing J(w,N)=−1 check in Paillier-Blum proof allows proof forgery | MITIGATED | Jacobi symbol check in `BiPrimeVerifier.basicChecks()` |
| Alpha-Rays (2021/1621)            | MtA range proof exploitation for key share bit leakage              | MITIGATED | Range proofs + EC-point binding in MtAwc                     |
| Nonce reuse / deterministic nonce | Multi-party nonce reuse enables full key recovery                   | MITIGATED | H3-hedged nonce generation per RFC 9591                      |

---

## 7. Protocol-specific security properties

### 7.1 FROST

| Property                             | Guarantee                                        | Condition                            |
|--------------------------------------|--------------------------------------------------|--------------------------------------|
| Existential Unforgeability (EUF-CMA) | Adversary cannot forge signatures                | < t participants corrupted           |
| Robustness                           | Signing can stop                                 | Participant fault                    |
| Identifiable Abort                   | Coordinator can identify misbehaving participant | Authenticated channel                |
| Non-deterministic Nonces             | Required for multi-party security                | H3 hedging + CSPRNG                  |
| BIP-340/341 Compatibility            | Schnorr/Taproot signatures verifiable on Bitcoin | secp256k1 BIP schemes only           |

### 7.2 GG20

| Property                             | Guarantee                                                 | Condition                                                        |
|--------------------------------------|-----------------------------------------------------------|------------------------------------------------------------------|
| Existential Unforgeability (EUF-CMA) | Adversary cannot forge signatures                         | < t participants corrupted; Paillier keys validated              |
| Identifiable Abort                   | Misbehaving participant identified via share verification | All ZK proofs verified                                           |
| Security Model                       | Standalone; supports separating sessions by unique session ID contexts | Unique `additionalContext` per session                |

### 7.3 Threshold ECIES

| Property                      | Guarantee                                                                             | Condition                                                          |
|-------------------------------|---------------------------------------------------------------------------------------|--------------------------------------------------------------------|
| IND-CCA2 (encryption)         | Ciphertext indistinguishable under chosen-ciphertext attack                           | HKDF domain separation; AEAD tag verification                      |
| Verifiable Partial Decryption | Each dᵢ is provably correct before combination                                        | All DLEQ proofs verified; Yᵢ sourced from authenticated DKG output |
| Identifiable Abort            | Faulty participant index exposed on DLEQ failure                                      | Authenticated channel                                              |
| Long-term Key Compromise      | Past ciphertexts remain safe only while fewer than t ECIES key shares are compromised | Threshold decryption key remains below threshold                   |


## 8. Limitations

1. **GG20 security model.** GG20 is proven secure in the standalone model, although it supports separating sessions by unique session ID contexts.
2. FROST, GG20, and Threshold ECIES rely on discrete logarithm hardness. In GG20, security of the Paillier computations additionally relies on the hardness of factoring.