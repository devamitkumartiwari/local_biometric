# local_biometric: advanced guide

Every option, every result field, every error code, and the details your server needs.
For the basics, start with the [README](../README.md).

- [Setup details](#setup-details)
- [Configuration options](#configuration-options)
- [Method parameters](#method-parameters)
- [Output formats](#output-formats)
- [Result objects](#result-objects)
- [Error codes](#error-codes)
- [Server-side integration](#server-side-integration)
- [Platform support](#platform-support)
- [Android version differences](#android-version-differences)
- [Windows](#windows)
- [Limitations & known issues](#limitations--known-issues)

---

## Setup details

### Android permissions

You don't need to add anything. `androidx.biometric` declares both permissions in its own
manifest, and Gradle merges them into your app automatically.

| Permission | Used on | Use case |
|---|---|---|
| `android.permission.USE_BIOMETRIC` | Android 9+ (API 28+) | Required by the system `BiometricPrompt`, which handles fingerprint, face and iris for every prompt (`verifyPresence`, enroll, sign, decrypt). |
| `android.permission.USE_FINGERPRINT` | Android 7–8.1 (API 24–27) | Those versions have no `BiometricPrompt`, so `androidx.biometric` falls back to the older `FingerprintManager` fingerprint API, which requires this permission. It's deprecated from API 28 but still needed for these devices. |

- **No runtime request:** both are *normal* permissions. Android grants them at install time and
  the user never sees a permission dialog, so you don't need to request them at runtime.
- **No separate face permission:** face and iris unlock go through `USE_BIOMETRIC`.
- **Optional:** you can declare them yourself to make them visible in your manifest. It's
  harmless:

```xml
<uses-permission android:name="android.permission.USE_BIOMETRIC" />
<uses-permission android:name="android.permission.USE_FINGERPRINT" />
```

### Android `MainActivity`

`BiometricPrompt` needs a `FragmentActivity`. Flutter's default template uses `FlutterActivity`,
so switch it:

```kotlin
import io.flutter.embedding.android.FlutterFragmentActivity

class MainActivity : FlutterFragmentActivity()
```

Without this, every prompt-issuing call fails with the error message
`Activity required: MainActivity must extend FlutterFragmentActivity`.

### Android build tooling

- **Tested with:** Flutter 3.50, AGP 9.3, Gradle 9.5 and Kotlin 2.4.
- **Kotlin plugin:** the plugin applies the Kotlin Gradle Plugin only when AGP 9's built-in Kotlin
  is off. So it builds both with and without `android.builtInKotlin`, and on AGP 8.

### iOS

`NSFaceIDUsageDescription` in `Info.plist` is required. Without it, Face ID prompts fail.
Swift Package Manager only (`flutter config --enable-swift-package-manager`). There is no podspec,
so an app with SPM turned off can't use this plugin on iOS or macOS. Apps with SPM on work even if
other plugins they use are CocoaPods-only. The
plugin is UIScene-safe.

---

## Configuration options

All fields are optional. Leave a field out to use its default.

### `IdentityEnrollmentConfig` (`enrollIdentity`)

| Field | Type | Default | Description |
|---|---|---|---|
| `signatureType` | `IdentitySignatureType` | `rsa` | `rsa` or `ecdsa`. Windows: `rsa` only (`ecdsa` returns `notSupported`). |
| `keySize` | `int` | 2048 / 256 | RSA: 2048 or 3072. ECDSA: 256, or 384 on Android (ES384). Check `supportedKeySizes`. Others return `notSupported` before any prompt. |
| `enforceBiometric` | `bool` | `false` | Show a biometric prompt during enrollment. |
| `useDeviceCredentials` | `bool` | `false` | Let the key be unlocked with PIN/passcode too. Android: API 30+ only. |
| `enableDecryption` | `bool` | `false` | Make the identity able to decrypt. On Android ECDSA this creates a separate decrypting key ("hybrid mode"). |
| `setInvalidatedByBiometricEnrollment` | `bool` | `true` | Invalidate the key when the enrolled biometrics change. |
| `failIfExists` | `bool` | `false` | Return `keyAlreadyExists` instead of replacing an existing alias. |
| `requireAuthentication` | `bool` | `true` | ⚠️ `false` = no prompt at all is needed to use the key. Background use only. |
| `persistAcrossBackgrounding` | `bool` | `false` | Retry the whole enrollment if the app is backgrounded mid-prompt. |
| `requireHardwareBacked` | `bool` | `false` | Return `notSupported` unless the key lives in secure hardware. Android checks with a throwaway key first, so the old identity is kept. Always `notSupported` for RSA on iOS/macOS and on Windows. |
| `unlockedDeviceRequired` | `bool` | `false` | Key only usable while the device is unlocked. Android API 28+ (`notSupported` below). iOS/macOS: already true for authenticated keys; also restricts `requireAuthentication: false` keys. Windows: `notSupported`. |
| `attestationChallenge` | `Uint8List` | none | Android: a fresh, single-use server challenge. The result's `attestationCertificateChain` carries the key attestation chain (DER, leaf first). Ignored elsewhere. |
| `fallbackButtonText` | `String` | none | Label for a fallback button on the `enforceBiometric` prompt. Tapping it returns `userFallback`. |
| `promptSubtitle` / `promptDescription` / `cancelButtonText` | `String` | platform default | Prompt text. |

Before it replaces an existing identity, `enrollIdentity` checks that the device has a screen
lock, and for a biometric-only key that a strong biometric is enrolled. It also checks the key
size and options, and shows the `enforceBiometric` prompt. If any of these fail, the existing
identity is left alone. Earlier versions replaced the key first.

### `IdentitySignatureConfig` (`signPayload`, `signPayloadBytes`) and `IdentityDecryptConfig` (`decryptPayload`)

| Field | Type | Default | Description |
|---|---|---|---|
| `allowDeviceCredentials` | `bool` | `false` | Allow PIN/passcode for this prompt. Android: API 30+ only. |
| `persistAcrossBackgrounding` | `bool` | `false` | Retry the whole call, including the prompt, if the app is backgrounded mid-prompt. |
| `fallbackButtonText` | `String` | none | Label for a fallback button (e.g. "Use PIN instead"). Tapping it returns `userFallback`. Android: replaces Cancel. iOS/macOS: shown when the system offers a fallback, e.g. after a failed Face ID scan. Ignored when device credentials are allowed, and on Windows. |
| `promptSubtitle` / `promptDescription` / `cancelButtonText` | `String` | platform default | Prompt text. |

Identities created with `requireAuthentication: false` sign and decrypt without any prompt, on
Android too (earlier Android versions still showed one).

### `PresencePromptConfig` (`verifyPresence`)

| Field | Type | Default | Description |
|---|---|---|---|
| `allowDeviceCredentials` | `bool` | `false` | Allow PIN/passcode fallback. |
| `biometricStrength` | `IdentityBiometricStrength` | `strong` | Android: `weak` also accepts class-2 biometrics, and enables PIN fallback on Android 7–10. |
| `sensitiveTransaction` | `bool` | `false` | Android: require an explicit tap after a passive face match. |
| `persistAcrossBackgrounding` | `bool` | `false` | Show the prompt again if the app was backgrounded mid-prompt. |
| `fallbackButtonText` | `String` | none | See the signature config above. |
| `subtitle` / `promptDescription` / `cancelButtonText` | `String` | platform default | Prompt text. |

### Input checks

Every prompting call checks its input in Dart first and returns `invalidInput` without a prompt:

- **Prompt text** (title, button labels): at most 512 UTF-16 code units, one line, no control
  characters, no bidirectional overrides, embeddings or isolates (U+202A–U+202E, U+2066–U+2069).
  Direction marks (LRM, RLM, ALM) are allowed for RTL translations. `promptSubtitle` /
  `promptDescription` may contain `\n`. A blank title shows the platform default.
- **Payloads**: at most 16 MiB (`LocalBiometricInputValidation.maxPayloadBytes`). Hex must be
  pairs of hex digits with no separators.
- **New aliases** (`enrollIdentity` only): not empty or whitespace-only, no leading or trailing
  whitespace, at most 128 UTF-8 bytes, not `.` or `..`, no `/`, `\`, control or bidirectional
  formatting characters, and not `default`, `LocalDefault` or `__default__`. Those three already
  name the default (`null`) identity on some platform. Identities created by earlier versions under
  such names still work with every other call.

### How `persistAcrossBackgrounding` works

When the system dismisses a prompt because the app went to the background, the plugin waits for
the app to come back. It then runs the **whole** call again from the start, including a new
prompt, up to 3 times. It never resumes halfway, because a half-finished crypto operation isn't
safe to continue.

On iOS/macOS, `stopAuthentication()` also ends the call with `systemCanceled`. So don't combine
`stopAuthentication()` with `persistAcrossBackgrounding: true` on the same call there.

---

## Method parameters

| Method | Parameters |
|---|---|
| `checkAvailability` | none |
| `isDeviceSecure` | none |
| `verifyPresence` | `promptMessage` (required), `config` |
| `enrollIdentity` | `keyAlias`, `config`, `keyFormat` (default `base64`), `promptMessage` |
| `signPayload` / `signPayloadBytes` | `payload` (required), `keyAlias`, `config`, `signatureFormat` (default `base64`), `keyFormat`, `promptMessage` |
| `decryptPayload` | `payload` (required), `keyAlias`, `payloadFormat` (default `base64`), `config`, `promptMessage` |
| `decryptPayloadBytes` | `payload` (`Uint8List`, required), `keyAlias`, `config`, `promptMessage` |
| `withDecryptedBytes` | `payload`, `use` (required); `keyAlias`, `config`, `promptMessage`, `onError`. Zeroes the plaintext after `use`. |
| `getIdentityStatus` | `keyAlias`, `checkValidity` (default `false`), `keyFormat`. Throws `PlatformException(notAvailable)` if the key store can't be read. |
| `revokeIdentity` | `keyAlias`. `true` when nothing is left under the alias. |
| `revokeAllIdentities` | none. Deletes only this plugin's items. `false` if something couldn't be deleted. |
| `listIdentityAliases` | none. The default identity is listed as `null`. Throws `PlatformException(notAvailable)` if the key store can't be read. |
| `supportedKeySizes` | `type`. Key sizes `enrollIdentity` accepts on this device. |
| `acknowledgeIdentityChange` | none |
| `stopAuthentication` | none. Returns `true` if a prompt was canceled. |
| `onIdentityChanged` | `Stream<IdentityStatus>`: `valid`, `changed`, `unavailable` |

If you leave out `keyAlias`, the call uses a single default identity.

---

## Output formats

| Enum | Values | Notes |
|---|---|---|
| `IdentityKeyFormat` | `base64`, `pem`, `hex`, `raw` | `raw` returns base64 text. Use `publicKeyBytes` for the actual bytes. |
| `IdentitySignatureFormat` | `base64`, `hex`, `raw` | `raw` returns base64 text. Use `signatureBytes` for the actual bytes. |
| `IdentityPayloadFormat` | `base64`, `hex`, `raw` | `raw` is parsed as base64. |

---

## Result objects

Every call reports failures in the result's `code` and `error` fields. Calls don't throw for
normal failures such as a cancel, a lockout or a missing key.

| Result | Fields |
|---|---|
| `IdentityAvailability` | `canAuthenticate`, `hasEnrolledBiometrics`, `availableBiometrics`, `reason`, `hasStrongBiometric`, `hasWeakBiometric`, `weakOnly` |
| `PresencePromptResult` | `success`, `code`, `error`, `authenticationType`, `nativeErrorCode`, `failedAttempts` |
| `IdentityEnrollmentResult` | `code`, `error`, `publicKey`, `publicKeyBytes`, `algorithm`, `keySize`, `isHybridMode`, `decryptingPublicKey`, `decryptingAlgorithm`, `decryptingKeySize`, `authenticationType`, `nativeErrorCode`, `failedAttempts`, `securityLevel`, `attestationCertificateChain` |
| `IdentitySignatureResult` | `code`, `error`, `signature`, `signatureBytes`, `publicKey`, `algorithm`, `keySize`, `authenticationType`, `nativeErrorCode`, `failedAttempts` |
| `IdentityDecryptResult` | `code`, `error`, `decryptedData` (UTF-8 text, `decryptPayload` only), `decryptedBytes`, `authenticationType`, `nativeErrorCode`, `failedAttempts` |
| `IdentityInfo` | `exists`, `isValid`, `algorithm`, `keySize`, `isHybridMode`, `publicKey`, `decryptingPublicKey`, `decryptingAlgorithm`, `decryptingKeySize`, `securityLevel`, `requiresAuthentication`, `invalidatedByBiometricEnrollment`, `allowsDeviceCredentials`, `attestationCertificateChain` |

`securityLevel` (`IdentityKeySecurityLevel`): `strongBox`, `trustedEnvironment`,
`secureHardware` (Android below API 31), `secureEnclave`, or `software`. RSA identities on
iOS/macOS report `software`: the RSA key is a software key that the Secure Enclave wraps.

`isValid` with `checkValidity: true` is now a real check on Android: a promptless
`Signature`/`Cipher` initialization detects a key the Keystore invalidated. Earlier Android
versions always reported `true`. On iOS/macOS, a `.biometryAny` key (created with
`setInvalidatedByBiometricEnrollment: false`) is reported invalid only once every biometric is
removed. A new fingerprint or face no longer counts.

`authenticationType` (`IdentityAuthType`) tells you how the user unlocked: `biometric`,
`credential` (PIN/passcode) or `unknown`.

`nativeErrorCode` is the platform's own code, for logging failures the plugin doesn't map yet:
the raw `BiometricPrompt` error code on Android (e.g. `"8"`), otherwise the exception class name
(e.g. `KeyStoreException(-26)`); the `LAError` or `OSStatus` code on iOS/macOS.

`failedAttempts` (Android only) counts the non-matching fingers or faces the user presented before
the call finished. It is `null` when no prompt was shown, and always `null` on iOS, macOS and
Windows. The system already enforces its own lockout, so don't run a separate attempt counter or
lockout in your app: cancels and system errors would end up counted as failed attempts.

### Strong and weak biometrics (Android)

Hardware-key operations (`enrollIdentity`, `signPayload`, `decryptPayload`) need a **strong**
(class 3) biometric. Many phones have a weak face unlock next to a strong fingerprint.

- `hasStrongBiometric`: a strong biometric is enrolled. Check this before offering key-backed
  signing or decryption.
- `hasWeakBiometric`: any biometric is enrolled, enough for `verifyPresence` with
  `biometricStrength: weak`.
- `weakOnly`: only a weak biometric is usable, typically face unlock with no fingerprint. Ask the
  user to add one with `openBiometricEnrollment()`.
- `availableBiometrics` lists the biometric **hardware**. Android has no public API saying which
  of them is strong, so a phone with weak face unlock still lists `face`. Don't show "Use Face"
  for a key-backed prompt based on this list alone.

On iOS and macOS, Face ID and Touch ID are both strong: `hasStrongBiometric` and
`hasWeakBiometric` equal `canAuthenticate`, and `weakOnly` is always `false`.

---

## Error codes

| `IdentityError` | Meaning | `isRecoverable` |
|---|---|---|
| `success` | Operation succeeded. | ✅ |
| `userCanceled` | User canceled, or `stopAuthentication()` was called. | ✅ |
| `authenticationFailed` | One attempt didn't match. Safe to retry (mostly iOS/macOS). | ✅ |
| `systemCanceled` | The OS dismissed the prompt (e.g. the app was backgrounded). | ✅ |
| `notInteractive` | The prompt couldn't be shown right now (iOS/macOS). | ✅ |
| `timeout` | The prompt gave up waiting, e.g. a face scan that never matched (Android). | ✅ |
| `unableToProcess` | The sensor couldn't read the scan, e.g. a dirty sensor (Android). | ✅ |
| `vendorError` | A device-maker specific error; some phones report face-unlock problems this way. See `nativeErrorCode` (Android). | ✅ |
| `keyNotAuthorized` | The prompt succeeded but the key still refused to sign/decrypt, seen on some OEM phones. Retry, ideally with a fingerprint (Android). | ✅ |
| `promptError` | `verifyPresence` couldn't show a prompt, e.g. no `FlutterFragmentActivity` on Android, or the Android prompt reported `ERROR_NO_SPACE`. | ✅ |
| `userFallback` | The user tapped the `fallbackButtonText` button. Show your alternative sign-in. | ❌ |
| `lockedOut` | Too many attempts. Temporary. | ❌ |
| `lockedOutPermanent` | Biometrics are locked until the device passcode is entered. | ❌ |
| `notAvailable` | Biometric hardware is unavailable right now. | ❌ |
| `notEnrolled` | No biometrics enrolled on the device. | ❌ |
| `notSupported` | No biometric hardware, or the operation, key size or option isn't supported on this device. | ❌ |
| `passcodeNotSet` | No device lock is set. | ❌ |
| `securityUpdateRequired` | The OS needs a security update before biometrics can be used. Also returned by the Android prompt (`ERROR_SECURITY_UPDATE_REQUIRED`). | ❌ |
| `keyNotFound` | No identity exists for this alias (Android used to return `unknown` here). | ❌ |
| `keyInvalidated` | The key was invalidated (e.g. by biometric re-enrollment). Re-enroll. | ❌ |
| `keyAlreadyExists` | `failIfExists` was set and the alias is taken. | ❌ |
| `invalidInput` | Malformed input: a bad base64 or hex payload, a ciphertext of the wrong size, or text that fails the [input checks](#input-checks). Returned before any prompt. | ❌ |
| `unknown` | Anything else. Check the `error` string. | ❌ |

The `IdentityErrorX` extension adds `isRecoverable` and `userMessage`, a short English fallback
text. Apps with localization should use their own text.

---

## Server-side integration

### Public keys

- Returned as **X.509 SubjectPublicKeyInfo (DER)**. The format is identical on Android and iOS.
- `base64` is the default. `pem` wraps it in `-----BEGIN PUBLIC KEY-----`.
- `publicKeyBytes` holds the raw DER bytes.

### Signatures (same on every platform)

| Identity | Algorithm | Encoding | Verify with (Java / OpenSSL name) |
|---|---|---|---|
| RSA-2048 | RSASSA-PKCS1-v1_5 with SHA-256 | raw | `SHA256withRSA` |
| ECDSA P-256 | ECDSA with SHA-256 | ASN.1 DER (X9.62) | `SHA256withECDSA` |

The message is hashed for you. Send the original payload to your server, not a digest.

### Encryption for `decryptPayload`

| Platform / identity | What to encrypt with | Payload layout |
|---|---|---|
| iOS/macOS, RSA | RSA-OAEP, SHA-256, **MGF1-SHA-256** | ciphertext |
| iOS/macOS, ECDSA | Apple ECIES `eciesEncryptionStandardX963SHA256AESGCM`, against `publicKey` | Apple's format: ephemeral key ‖ ciphertext ‖ tag |
| Android, RSA (`enableDecryption: true`) | RSA-OAEP, SHA-256, **MGF1-SHA-1** | ciphertext |
| Android, ECDSA (`enableDecryption: true`, hybrid) | ECDH P-256 against **`decryptingPublicKey`**, then ANSI X9.63 KDF with SHA-256 (no shared info). The first 32 bytes are the AES-256 key; the next 12 bytes are the GCM IV. | 65-byte uncompressed ephemeral public key ‖ AES-GCM ciphertext ‖ 16-byte tag |
| Windows, RSA | RSA-OAEP-SHA256 | ciphertext |

> **Android and iOS need different server-side encryption.**
> - RSA: iOS/macOS use MGF1-SHA-256. Android uses MGF1-**SHA-1**: the plugin now passes an explicit
>   `OAEPParameterSpec(SHA-256, MGF1, SHA-1)`, because Android Keystore keys only accept
>   MGF1-SHA-1 unless created with `setMgf1Digests` (API 34+). That is also what the earlier
>   implicit transformation resolved to, so existing ciphertexts keep decrypting.
> - Android's hybrid-EC envelope is not the same format as Apple's ECIES.
>
> Record each user's platform at enrollment and encrypt accordingly.
>
> Android checks the ciphertext before prompting: an RSA ciphertext must be exactly the key size
> in bytes, and a hybrid one must start with an uncompressed P-256 point. A malformed payload
> returns `invalidInput` without a biometric scan.
>
> `decryptPayloadBytes` takes the ciphertext as bytes and returns the plaintext only as
> `decryptedBytes`. `decryptPayload` now fills `decryptedBytes` too. `withDecryptedBytes` and
> `LocalBiometric.zeroizeBytes` overwrite the plaintext when you're done with it. This is best
> effort, since Dart can't erase copies made elsewhere.

### How RSA works on iOS/macOS

The Secure Enclave only supports EC keys, so an RSA identity is built in two layers:
- A software RSA key (2048 or 3072 bits), which does the actual signing and decrypting.
- A Secure Enclave EC key that encrypts the RSA key. The RSA key is decrypted in memory only after
  biometric approval, and only for that one operation.

---

## Platform support

| | Android | iOS | macOS | Windows |
|---|---|---|---|---|
| Minimum OS | API 24 (Android 7.0) | iOS 16.0 | macOS 13.0 | Windows 10+ with Windows Hello |
| `checkAvailability` | ✅ | ✅ | ✅ | ✅ |
| `verifyPresence` | ✅ | ✅ | ✅ | ✅ Windows Hello (PIN always offered) |
| `enrollIdentity` / `signPayload` / `signPayloadBytes` | ✅ RSA-2048/3072, P-256/384 | ✅ RSA-2048/3072, P-256 | ✅ RSA-2048/3072, P-256 | ✅ RSA-2048 only |
| `decryptPayload` / `decryptPayloadBytes` | ✅ | ✅ | ✅ | ⚠️ undocumented Windows API |
| `onIdentityChanged` | ✅ | ✅ | ✅ | ❌ |
| `stopAuthentication` | ✅ | ✅ | ✅ | ❌ |
| `getIdentityStatus` / `revokeIdentity` / `revokeAllIdentities` / `listIdentityAliases` / `isDeviceSecure` | ✅ | ✅ | ✅ | ✅ |
| Key attestation (`attestationChallenge`) | ✅ | ❌ | ❌ | ❌ |
| `securityLevel` | ✅ | ✅ | ✅ | ❌ (`null`) |
| Secure hardware | StrongBox, else TEE | Secure Enclave | Secure Enclave | TPM via Windows Hello |

macOS runs the same Swift code as iOS.

---

## Android version differences

Every feature works from Android 7.0 (API 24), but some behave differently on older versions:

| Feature | Android 7–8.1 (API 24–27) | Android 9–10 (API 28–29) | Android 11+ (API 30+) |
|---|---|---|---|
| Presence, enroll, sign, decrypt, `onIdentityChanged` | ✅ | ✅ | ✅ |
| Biometric types | Fingerprint only | Fingerprint; face/iris only where the OEM ships a class-3 sensor | Same as API 28–29 |
| PIN/pattern fallback for key operations (`useDeviceCredentials` / `allowDeviceCredentials`) | ❌ Biometric-only | ❌ Biometric-only | ✅ |
| PIN/pattern fallback for `verifyPresence` | ✅ With `biometricStrength: weak` | ✅ With `biometricStrength: weak` | ✅ |
| StrongBox-backed keys | ❌ (TEE) | ✅ Where present | ✅ Where present |
| `sensitiveTransaction` | No effect | No effect on API 28; hint on API 29 | Hint |
| `lockedOutPermanent` | API 24–25 report only `lockedOut` | ✅ | ✅ |
| `securityUpdateRequired` | — | — | ✅ |

---

## Windows

- Built on `KeyCredentialManager` (Windows Hello) for enroll, sign, status and revoke. RSA-2048
  only: `ecdsa`, other key sizes, `requireHardwareBacked` and `unlockedDeviceRequired` return
  `notSupported`.
- `verifyPresence`, `checkAvailability` and `isDeviceSecure` use `UserConsentVerifier`. Windows
  Hello always offers the PIN, so `allowDeviceCredentials: false` can't be enforced.
- `KeyCredentialManager` can't list credentials, so the plugin keeps an alias index in
  `HKCU\Software\local_biometric\<app hash>\Aliases` for `listIdentityAliases` and
  `revokeAllIdentities`. Aliases created before 0.0.6 are added the first time they are used
  (`signPayload` or `getIdentityStatus`). `revokeAllIdentities` always includes the default
  identity.
- `acknowledgeIdentityChange` does nothing: Windows Hello keys aren't invalidated by a new
  biometric.
- `decryptPayload` uses an **undocumented** NCrypt path against the Microsoft Passport KSP. It may
  stop working after a Windows update.
- `stopAuthentication`, `persistAcrossBackgrounding`, `sensitiveTransaction`,
  `fallbackButtonText` and `requireAuthentication: false` have no effect.
- `payloadFormat: raw` now decodes as base64, as on Android and iOS. Earlier Windows versions took
  the string's UTF-8 bytes.

---

## Limitations & known issues

- **Emulators and simulators** can't fully exercise biometrics or secure hardware. Test on a real
  device. Android emulators can simulate a fingerprint with `adb -e emu finger touch 1`.
- **A device lock is required.** If the user removes their passcode or lock screen, all identities
  are permanently invalidated.
- **Lockouts** can only be cleared by the user entering the device passcode. There is no
  programmatic reset.
- **Android `getIdentityStatus(checkValidity: true)`** currently reports `isValid: true` whenever
  the key exists. Rely on `onIdentityChanged`, or on `keyInvalidated` from sign and decrypt.
- **Android missing-key error:** sign and decrypt on a missing identity currently report `unknown`
  with the message "Identity not found", not `keyNotFound`.
- **Android PIN fallback for key operations** (`useDeviceCredentials` / `allowDeviceCredentials`)
  needs Android 11+. Below that it quietly becomes biometric-only.
- **Cross-platform decryption formats** are under verification. See
  [Server-side integration](#server-side-integration).
