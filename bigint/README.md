# anvil-bigint

Coordinates:

```text
org.exploit.anvil:bigint:0.4.1
```

Java packages:

```text
org.exploit.bigint
org.exploit.bigint.util
org.exploit.bigint.model
```

`bigint` provides a GMP-backed `BigInt` type used by the rest of Anvil for
scalar arithmetic, modular arithmetic, prime generation, and native-size integer
serialization.

## Primary API

| Type | Purpose |
| --- | --- |
| `BigInt` | Mutable native GMP integer wrapped as a Java object with arithmetic, modular arithmetic, conversion, comparison, and destruction methods. |
| `LibGMP` | Native loader for GMP. |
| `CSPRNG` | Shared `SecureRandom` provider using `SecureRandom.getInstanceStrong()` when available. |
| `PrimeNumberGenerator` | Parallel prime, Blum prime, and Blum-pair generation. |
| `BlumPair` | Pair of generated Blum primes. |

## Usage

```groovy
dependencies {
    implementation platform("org.exploit.anvil:bom:0.4.1")
    implementation "org.exploit.anvil:bigint"
}
```

```java
import org.exploit.bigint.BigInt;
import org.exploit.bigint.LibGMP;
import org.exploit.bigint.util.PrimeNumberGenerator;

LibGMP.load();

try (var x = BigInt.valueOf(42);
     var y = BigInt.valueOf(17);
     var n = PrimeNumberGenerator.generate(256);
     var z = x.multiply(y).mod(n)) {
    byte[] encoded = z.toUnsignedByteArray(32);
}
```

## Arithmetic Surface

`BigInt` includes:

```text
add, subtract, multiply, divide, remainder
pow, modPow, modPowSec
mod, modInverse, modInverseSec
gcd, jacobi, isProbablePrime
shiftLeft, shiftRight, testBit, bitLength
modMul, modMulSec
multiExp2, multiExp2Sec, multiExp2Signed
toByteArray, toUnsignedByteArray, toJavaInt
destroy, close, isDestroyed
```

Methods with `Sec` in the name call GMP secure-operation variants or secure
helpers where the wrapper implements them.

`BigInt.CrtModPow` reuses copied CRT parameters for coprime odd moduli.
`forPrimes(p, q, inverse)` additionally reduces long exponents modulo `p-1`
and `q-1` through GMP secure primitives. The caller must supply actual distinct
odd primes, a valid `p^-1 mod q`, and public operand sizes. Reduced exponents
use fixed factor limb widths. The ordinary constructor also supports composite
moduli and does not apply this reduction. Close a context only after every
concurrent call has finished; closing wipes its private buffers.

## Runtime

Load GMP explicitly with `LibGMP.load()` before the first use of `BigInt`,
including its constants. `BigInt` does not load native libraries automatically.
The loader tries a bundled resource under `natives/{os}-{arch}/` first and uses
`System.loadLibrary("gmp")` only when that resource is absent. Errors extracting
or loading an existing bundled library propagate without a system fallback.

By default, Anvil selects a `SecureRandom` from the JDK. To use a configured
PKCS#11 provider, select its RNG during application startup, before any Anvil
operation that needs randomness.

```java
import java.security.SecureRandom;
import org.exploit.bigint.util.CSPRNG;

CSPRNG.configure(SecureRandom.getInstance("PKCS11", provider));
```

The source is selected once. Changing it after configuration or first use
throws `IllegalStateException`. Failures from the selected provider propagate
to the calling operation.

This entry point configures the same source as [`util.CSPRNG`](../util/README.md#random-source).

Applications that use this module through the class path should launch with:

```bash
--enable-native-access=ALL-UNNAMED
```

`BigInt` implements `Destroyable` and `AutoCloseable`. Close or destroy
temporary values that hold secret material.
