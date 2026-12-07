# Paillier

Coordinates:

```text
org.exploit.anvil:paillier:0.4.1
```

Java package:

```text
org.exploit.crypto.paillier
```

`paillier` provides Paillier key generation, encryption/decryption, randomness
tracking, MtA helper flows, and Paillier-related zero-knowledge proof types.

## Primary API

| Area | Types |
| --- | --- |
| Encryption | `Paillier`, `PaillierEncryption`, `PaillierRandomizer` |
| Keys | `PaillierKeyPair`, `PaillierPublicKey`, `PaillierPrivateKey` |
| MtA | `MtAProtocol`, `MtAEncryptionResult`, `MtAInitiatorMessage`, `BasicMtAResult`, `ProvedMtAResult` |
| Setup | `ZKSetup` |
| ZK proofs | `PaillierRangeProof`, `PaillierRespondentProof`, `BiPrimeBlumProof`, `NoSmallFactorProof` |
| ZK provers | `PaillierRangeProver`, `PaillierRespondentProver`, `BiPrimeProver`, `NoSmallFactorProver` |
| ZK verifiers | `PaillierRangeVerifier`, `PaillierRespondentVerifier`, `BiPrimeVerifier`, `NoSmallFactorVerifier` |

## Usage

```groovy
dependencies {
    implementation platform("org.exploit.anvil:bom:0.5.0")
    implementation "org.exploit.anvil:paillier"
}
```

```java
import org.exploit.bigint.BigInt;
import org.exploit.crypto.paillier.Paillier;

var keyPair = Paillier.generateKeyPair(2048);
var paillier = new Paillier(keyPair);

try (var message = BigInt.valueOf(42);
     var ciphertext = paillier.encrypt(message);
     var decrypted = paillier.decrypt(ciphertext)) {
    boolean ok = message.equals(decrypted);
}
```

## Message range

`Paillier.encrypt(BigInt)` accepts messages in `[0, n)`.
`Paillier.decrypt(BigInt)` accepts ciphertexts in `[0, n^2)`.

`encryptWithRandomness(BigInt)` returns both the ciphertext and the random
value used by the encryption operation.

## MtA flow

`MtAProtocol` exposes initiator and respondent helpers for encrypted
multiplication-to-additive-share flows:

```text
generateEncryption
generatePeerMessage
generateInitiatorMessage
computeCjWithY
verifyInitiatorRangeProof
verifyInitiatorFactorProof
verifyInitiatorBiPrimeProof
verifyRespondentProof
decryptCj
computeBeta
```

The proved respondent path is generic over `WeierstrassPointOps` and is used by
threshold modules that bind the proof to elliptic-curve values.

## Paillier-Blum modulus proof

`BiPrimeProver` and `BiPrimeVerifier` prove that `N = p*q` with
`p = q = 3 (mod 4)` and `gcd(N, phi(N)) = 1`. The proof has two parts:

- `blumRounds` fourth-root rounds (`xs`, `aBits`, `bBits`) prove the Blum
  structure with soundness error `2^-blumRounds`. The default is 80.
- `BiPrimeProofSupport.NTH_ROOT_ROUNDS` = 8 N-th root rounds (`zs`) prove
  `gcd(N, phi(N)) = 1`. The verifier rejects any `N` with a prime factor below
  `2^16`, so each round has soundness error below `2^-16` and all 8 together
  stay below `2^-128`.

The two parts use domain-separated Fiat-Shamir challenges bound to `N`, `w` and
the statement context. Prover and verifier must use the same `blumRounds`.

## Auxiliary setup certificates

`ZKSetup.generate(bits)` and `generateWithSecrets(bits)` generate a tough Blum
modulus and related bases `h1 = h2^lambda mod hatN`. Use at least 2048 bits in
production. Tests may use 512-bit parameters. Each factor's
quadratic-residue order is a product of distinct primes of at least 255 bits,
and the two orders are coprime. The shifted 256-bit random exponent relies on
the Short Exponent Indistinguishability (SEI) assumption described in
[ePrint 2024/1950, sections 2.3.2 to 2.3.3 and 5.6](https://eprint.iacr.org/2024/1950.pdf).

Transport all four fields, including the 6544-byte `proof()`:

```java
var received = new ZKSetup(hatN, h1, h2, proof);
received.requireVerified();
```

The 128-bit Fiat-Shamir proof certifies the relation `h1 in <h2>`. Commitment
binding relies on the modulus structure supplied by the honest party's generator.
Verifying the relation in a peer's parameters prevents an unmatched subgroup
from removing the commitment mask. Range, Respondent, NoSmallFactor, and proved
MtA paths enforce this check before secret computations. GG20 also checks at
`storeZKSetup`. Missing or invalid certificates are rejected.

`ZKSetup` caches successful verification on the certificate instance. Use
`generateWithSecrets(bits)` when local verification needs the factors. Keep the
returned `ZKSetupSecrets` open while those verifiers use it, then close it to
erase the factors. Send only `publicSetup()` to peers.

Adapters that use the three-argument constructor can decode older records.
Use the four-argument constructor to verify a received certificate. For
threshold-keeper, include `proof()` in `ZKSetupDto` and pass it to `unwrap`.

## Dependencies

This module depends on `bigint`, `ecc-spi`, `util`, and the ZK proof interfaces.
Use try-with-resources for objects that own native `BigInt` values and provide
`close()`. Call `destroy()` on a private key after the last operation using it.
