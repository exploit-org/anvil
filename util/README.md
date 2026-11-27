# anvil-util

Coordinates:

```text
org.exploit.anvil:util:0.4.0
```

Java package:

```text
org.exploit.anvil.util
```

`util` contains shared helper code used by Anvil modules that need stable byte
composition and digest creation without duplicating local utility classes.

## Primary API

| Type | Methods |
| --- | --- |
| `Bytes` | `concat(List<byte[]>)`, `concat(byte[]...)`, `encode(byte[]...)` |
| `Digests` | `sha256(byte[])`, `sha512(byte[])`, `digest(String, byte[])`, `newDigest(String)` |
| `CSPRNG` | `configure(SecureRandom)`, `get()` |

`Bytes.encode(...)` writes each byte array as a 4-byte big-endian length followed
by the raw bytes. This is used for transcript-style domain-separated inputs
where concatenation alone is ambiguous.

## Usage

```groovy
dependencies {
    implementation platform("org.exploit.anvil:bom:0.4.0")
    implementation "org.exploit.anvil:util"
}
```

```java
import org.exploit.anvil.util.Bytes;
import org.exploit.anvil.util.Digests;

byte[] transcript = Bytes.encode(sessionId, participantId, publicKey);
byte[] challenge = Digests.sha256(transcript);
```

## Random source

Prefer an HSM as the source of randomness. Anvil obtains randomness from the
JDK by default. If you use an HSM, select its `SecureRandom` at startup before
creating components that use randomness.

```java
import java.security.SecureRandom;
import org.exploit.anvil.util.CSPRNG;

CSPRNG.configure(SecureRandom.getInstance("PKCS11", provider));
```

Anvil selects the source once per class loader. A later call to `configure`
throws `IllegalStateException`. Providers can fail an operation by throwing
from `SecureRandom`. Components that accept an explicit `SecureRandom` use
that instance for the operation.

## Dependency Model

This module has no Anvil dependencies. Other Anvil modules depend on it as a
normal Gradle/Maven dependency; it is not embedded or shaded into those
artifacts.
