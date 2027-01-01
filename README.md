# local_biometric

[![pub package](https://img.shields.io/pub/v/local_biometric.svg)](https://pub.dev/packages/local_biometric)
[![pub points](https://img.shields.io/pub/points/local_biometric)](https://pub.dev/packages/local_biometric/score)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![platforms](https://img.shields.io/badge/platform-android%20%7C%20ios%20%7C%20macos%20%7C%20windows-lightgrey.svg)](#platform-support)

**Biometric sign-in and hardware-backed keys for Flutter.**

Confirm the user is present with fingerprint, face or passcode. Or go further: create an RSA or
ECDSA key pair inside the **Secure Enclave** (iOS/macOS) or **Android Keystore / StrongBox**, and
sign or decrypt only after the user approves. The private key never leaves the secure hardware,
not even to your Dart code.

<p align="center">
  <img src="https://raw.githubusercontent.com/devamitkumartiwari/local_biometric/main/doc/screenshots/home.png" width="200" alt="Example app home screen">
  <img src="https://raw.githubusercontent.com/devamitkumartiwari/local_biometric/main/doc/screenshots/simple.png" width="200" alt="Presence check options">
  <img src="https://raw.githubusercontent.com/devamitkumartiwari/local_biometric/main/doc/screenshots/encrypted.png" width="200" alt="Enrolling a hardware-backed identity">
  <img src="https://raw.githubusercontent.com/devamitkumartiwari/local_biometric/main/doc/screenshots/management.png" width="200" alt="Identity status and revoke">
</p>

## Highlights

- 🔐 **Keys in secure hardware.** RSA-2048/3072 and ECDSA P-256 (plus P-384 on Android), with
  StrongBox, TEE or Secure Enclave backing, reported as `securityLevel`.
- ✍️ **Sign and decrypt behind a biometric prompt.** Strings or raw bytes; standard
  `SHA256withRSA` / `SHA256withECDSA` signatures that any server library verifies.
- 🧾 **Android key attestation.** Pass a server challenge and get the certificate chain back.
- 👆 **Presence checks** with your own prompt text, PIN/passcode fallback and a custom fallback
  button.
- 🔄 **Biometric-change events.** Know when a fingerprint or face was added, so you can ask the
  user to enroll again.
- 🛡️ **Safe by default.** Input is checked before any prompt, re-enrolling never loses the old
  key on failure, and revoking touches only this plugin's keys.
- 🧩 **One error enum everywhere.** Calls don't throw for normal failures; every result carries an
  `IdentityError` with `isRecoverable` and a ready-to-show `userMessage`.
- 🧪 **Testable.** Pass a fake API to `LocalBiometric(api: ...)` in unit tests.

## Install

```yaml
dependencies:
  local_biometric: ^0.0.6
```

```dart
import 'package:local_biometric/local_biometric.dart';
```

Requires **Android 7.0+ (API 24)**, **iOS 16+**, **macOS 13+** or **Windows 10+**
([partial support](#platform-support)).

### Android

Make `MainActivity` extend `FlutterFragmentActivity`:

```kotlin
import io.flutter.embedding.android.FlutterFragmentActivity

class MainActivity : FlutterFragmentActivity()
```

The permissions are added for you and granted at install time, so the user never sees a dialog:

| Permission | Android version | Used for |
|---|---|---|
| `USE_BIOMETRIC` | 9+ (API 28+) | The system biometric prompt: fingerprint, face and iris. |
| `USE_FINGERPRINT` | 7–8.1 (API 24–27) | Fingerprint on older phones. |

No camera permission is needed: the system runs the face scan itself.
[More about permissions](doc/advanced.md#android-permissions)

### iOS

Add a Face ID reason to `ios/Runner/Info.plist`:

```xml
<key>NSFaceIDUsageDescription</key>
<string>Confirm it's you to sign in.</string>
```

Set the deployment target to 16.0 (Runner → General → Minimum Deployments).

### iOS and macOS: Swift Package Manager

The plugin ships as a Swift package only (no CocoaPods podspec). Other plugins in your app can
still use CocoaPods. If SPM is off, turn it on:

```bash
flutter config --enable-swift-package-manager
```

If a build fails with *"requires minimum platform version 16.0 … but this target supports 15.0"*
after you set the target, build again or run `flutter clean`. Flutter can briefly reset its
generated plugin package to 15.0 right after your dependencies change.

## Quick start

```dart
final biometric = LocalBiometric();

// 1. Is the user present? No keys involved.
final presence = await biometric.verifyPresence(promptMessage: "Confirm it's you");
if (presence.success == true) { /* unlocked */ }

// 2. Create a hardware key and register its public key with your server.
final key = await biometric.enrollIdentity(keyAlias: 'login_key');
await api.register(key.publicKey!);

// 3. Sign a server challenge. The user sees a biometric prompt.
final sig = await biometric.signPayload(payload: challenge, keyAlias: 'login_key');

// 4. Check the result code. Calls don't throw for normal failures.
if (sig.code == IdentityError.success) {
  await api.verify(challenge, sig.signature!);
} else {
  print(sig.code!.userMessage);
}
```

## API at a glance

| Method | What it does | Prompt |
|---|---|---|
| [`checkAvailability()`](#check-availability) | Biometric hardware, strong/weak status, and why not if unavailable | – |
| `isDeviceSecure()` | Whether a screen lock is set | – |
| [`verifyPresence()`](#verify-presence) | Confirms the user is there | ✅ |
| [`enrollIdentity()`](#enroll-an-identity) | Creates a key pair, returns the public key | optional |
| [`signPayload()` / `signPayloadBytes()`](#sign) | Signs a string or bytes | ✅ |
| [`decryptPayload()` / `decryptPayloadBytes()`](#decrypt) | Decrypts to text or bytes | ✅ |
| [`withDecryptedBytes()`](#decrypt) | Decrypts, runs your callback, then zeroes the plaintext | ✅ |
| [`getIdentityStatus()`](#status--revoke) | Algorithm, size, security level, validity | – |
| [`listIdentityAliases()`](#status--revoke) | Every key this plugin created | – |
| `supportedKeySizes(type)` | Key sizes this device can create | – |
| [`revokeIdentity()` / `revokeAllIdentities()`](#status--revoke) | Deletes keys | – |
| [`onIdentityChanged`](#react-to-biometric-changes) / `acknowledgeIdentityChange()` | Biometric-change events | – |
| [`stopAuthentication()`](#cancel-a-prompt) | Closes the prompt that's showing | – |
| `openBiometricEnrollment()` | Opens Android's "add a fingerprint" screen | – |

---

## Presence

### Check availability

```dart
final a = await biometric.checkAvailability();
a.canAuthenticate;      // true / false
a.availableBiometrics;  // hardware: [fingerprint, face, ...]
a.hasStrongBiometric;   // needed for hardware keys (sign/decrypt)
a.reason;               // e.g. NOT_ENROLLED, lockedOut

if (a.weakOnly == true) {
  // e.g. face unlock but no fingerprint: keys won't work until one is added
  await biometric.openBiometricEnrollment(); // Android; returns false elsewhere
}
```

On Android, `availableBiometrics` lists hardware, not strength: a weak face unlock still shows
up as `face`. Use `hasStrongBiometric` to decide.
[More](doc/advanced.md#strong-and-weak-biometrics-android)

### Verify presence

```dart
final result = await biometric.verifyPresence(
  promptMessage: 'Confirm payment of \$25',
  config: PresencePromptConfig(
    subtitle: 'Payment',
    cancelButtonText: 'Not now',
    sensitiveTransaction: true, // Android: needs a tap even after a passive face match
  ),
);
result.authenticationType; // biometric or credential
```

[Example](example/lib/pages/simple_auth_page.dart) ·
[all options](doc/advanced.md#presencepromptconfig-verifypresence)

### PIN / passcode fallback

Let the device PIN stand in for biometrics, or show your own fallback button:

```dart
await biometric.verifyPresence(
  promptMessage: 'Unlock',
  config: PresencePromptConfig(
    allowDeviceCredentials: true,
    biometricStrength: IdentityBiometricStrength.weak, // also allows PIN on Android 7–10
  ),
);

// Or: a button that returns IdentityError.userFallback so you can show your own login.
config: PresencePromptConfig(fallbackButtonText: 'Use password'),
```

[Android version differences](doc/advanced.md#android-version-differences)

---

## Hardware keys

### Enroll an identity

```dart
final sizes = await biometric.supportedKeySizes(IdentitySignatureType.ecdsa); // e.g. [256, 384]

final key = await biometric.enrollIdentity(
  keyAlias: 'login_key',
  keyFormat: IdentityKeyFormat.pem,
  config: IdentityEnrollmentConfig(
    signatureType: IdentitySignatureType.ecdsa,
    enforceBiometric: true,       // prompt during enrollment too
    failIfExists: true,           // don't replace an existing key
    requireHardwareBacked: true,  // fail rather than create a software key
    attestationChallenge: nonce,  // Android: returns attestationCertificateChain
  ),
);
key.publicKey;      // -----BEGIN PUBLIC KEY----- ...
key.securityLevel;  // strongBox, trustedEnvironment, secureEnclave, ...
```

| `IdentityEnrollmentConfig` option | Effect |
|---|---|
| `signatureType` / `keySize` | RSA 2048 (default) or 3072; ECDSA 256, or 384 on Android |
| `enableDecryption` | The identity can also decrypt |
| `useDeviceCredentials` | The device PIN can unlock the key as well |
| `setInvalidatedByBiometricEnrollment: false` | The key survives a new fingerprint or face |
| `requireHardwareBacked` | Fail instead of creating a key outside secure hardware |
| `unlockedDeviceRequired` | The key only works while the device is unlocked |
| `attestationChallenge` | Android key attestation chain for your server |
| `fallbackButtonText` | A fallback button that returns `userFallback` |
| `requireAuthentication: false` | No prompt at all. Background use only. |

If the device has no screen lock, no usable biometric, or doesn't support an option, enrollment
fails **before** it touches an existing key under the same alias.

[Example](example/lib/pages/encrypted_auth_page.dart) ·
[all options](doc/advanced.md#identityenrollmentconfig-enrollidentity)

### Sign

Each signature needs a fresh biometric approval.

```dart
final sig = await biometric.signPayload(
  payload: 'nonce-8f3a2c',
  keyAlias: 'login_key',
  promptMessage: 'Sign in',
);
sig.signature;      // base64 (or hex)
sig.signatureBytes; // raw bytes

await biometric.signPayloadBytes(payload: utf8.encode('{"amount":25}'), keyAlias: 'login_key');
```

Signatures are `SHA256withRSA` or `SHA256withECDSA` (`SHA384withECDSA` for P-384).
[Server guide](doc/advanced.md#server-side-integration)

### Decrypt

Your server encrypts to the identity's public key; only this device, after a biometric check,
can read it.

```dart
await biometric.enrollIdentity(
  keyAlias: 'vault_key',
  config: IdentityEnrollmentConfig(enableDecryption: true),
);

final d = await biometric.decryptPayload(payload: encryptedBase64, keyAlias: 'vault_key');
d.decryptedData; // String

// Binary plaintext, overwritten with zeros when your callback returns:
await biometric.withDecryptedBytes(
  payload: ciphertextBytes,
  keyAlias: 'vault_key',
  use: (plaintext) => storeKeyMaterial(plaintext),
);
```

[Which encryption to use on your server](doc/advanced.md#encryption-for-decryptpayload)

### Status & revoke

No prompt needed.

```dart
final info = await biometric.getIdentityStatus(keyAlias: 'login_key', checkValidity: true);
info.exists; info.isValid; info.algorithm; info.keySize; info.securityLevel;

final aliases = await biometric.listIdentityAliases(); // null = the default key

await biometric.revokeIdentity(keyAlias: 'login_key'); // one key
await biometric.revokeAllIdentities();                 // every key this plugin made
```

`getIdentityStatus` and `listIdentityAliases` throw `PlatformException(notAvailable)` if the key
store can't be read. Retry rather than treating the key as missing.
[Example](example/lib/pages/management_page.dart)

### Several keys

Give each purpose its own `keyAlias`. Leave it out to use one default key.

```dart
await biometric.enrollIdentity(keyAlias: 'login_key');
await biometric.enrollIdentity(keyAlias: 'payment_key');
```

---

## Staying in control

### React to biometric changes

By default a key stops working when the user adds or removes a fingerprint or face:

```dart
biometric.onIdentityChanged.listen((status) async {
  if (status == IdentityStatus.changed) {
    await biometric.revokeIdentity(keyAlias: 'login_key');
    // ask the user to enroll again, then:
    await biometric.acknowledgeIdentityChange();
  }
});
```

### Cancel a prompt

```dart
await biometric.stopAuthentication(); // the call returns userCanceled
```

### Survive backgrounding

If the app goes to the background while a prompt is open, the call starts again from the
beginning when the user returns:

```dart
config: IdentitySignatureConfig(persistAcrossBackgrounding: true),
```

[How it works](doc/advanced.md#how-persistacrossbackgrounding-works)

### Lockouts

After too many failed attempts biometrics lock; the device passcode unlocks them:

```dart
if (result.code == IdentityError.lockedOut ||
    result.code == IdentityError.lockedOutPermanent) {
  await biometric.verifyPresence(
    promptMessage: 'Enter your passcode to re-enable biometrics',
    config: PresencePromptConfig(
      allowDeviceCredentials: true,
      biometricStrength: IdentityBiometricStrength.weak,
    ),
  );
}
```

---

## Errors

Every result carries the same `IdentityError` codes on every platform, plus `nativeErrorCode`
(the raw platform code) and, on Android, `failedAttempts`.

```dart
final code = result.code ?? IdentityError.unknown;
if (code.isRecoverable) {
  // show "Try again"
} else {
  showDialog(
    context: context,
    builder: (_) => AlertDialog(content: Text(code.userMessage)),
  );
}
```

Bad input (prompt text over 512 characters or with control characters, payloads over 16 MiB,
reserved aliases such as `default`) returns `invalidInput` **before** any prompt appears.
[Input checks](doc/advanced.md#input-checks) ·
[all error codes](doc/advanced.md#error-codes)

## Testing

Pass a fake API to unit-test your app's logic without a device:

```dart
class FakeApi extends LocalBiometricApi {
  @override
  Future<PresencePromptResult> verifyPresence(
    String promptMessage,
    PresencePromptConfig? config,
  ) async => PresencePromptResult(success: true, code: IdentityError.success);
}

final biometric = LocalBiometric(api: FakeApi());
```

For the real thing, use a physical device: emulators can't fully use secure hardware. On an
Android emulator, `adb -e emu finger touch 1` simulates a fingerprint.

## Platform support

| | Android | iOS | macOS | Windows |
|---|---|---|---|---|
| Presence check | ✅ | ✅ | ✅ | ✅ Windows Hello |
| Enroll & sign | ✅ | ✅ | ✅ | ✅ RSA-2048 only |
| RSA-3072 | ✅ | ✅ | ✅ | ❌ |
| ECDSA P-256 / P-384 | ✅ / ✅ | ✅ / ❌ | ✅ / ❌ | ❌ |
| Decrypt | ✅ | ✅ | ✅ | ⚠️ experimental |
| Status, list, revoke | ✅ | ✅ | ✅ | ✅ |
| Key attestation | ✅ | ❌ | ❌ | ❌ |
| Biometric-change events, cancel | ✅ | ✅ | ✅ | ❌ |
| Secure hardware | StrongBox / TEE | Secure Enclave | Secure Enclave | TPM |

Some features depend on the Android version; for example, PIN fallback for keys needs Android 11.
See [Android version differences](doc/advanced.md#android-version-differences) and the
[Windows notes](doc/advanced.md#windows).

## Good to know

- **The private key never reaches Dart.** You only get the public key, signatures and decrypted
  data.
- **A screen lock is required for keys.** Removing it permanently invalidates every key.
- **Lockouts can't be reset in code.** Only the user's passcode clears them.
- **On iOS, RSA keys are wrapped.** The Secure Enclave only holds EC keys, so an RSA key is stored
  encrypted by one. [Details](doc/advanced.md#how-rsa-works-on-iosmacos)

More in [Limitations & known issues](doc/advanced.md#limitations--known-issues).

## What's new in 0.0.6

- **Decrypt bytes** with `decryptPayloadBytes` and `withDecryptedBytes`.
- **More key options:** RSA-3072, ECDSA P-384 (Android), `requireHardwareBacked`,
  `unlockedDeviceRequired` and Android key attestation.
- **Key details:** `securityLevel`, `listIdentityAliases()` and `supportedKeySizes()`.
- **Fallback button** on every prompt, with the new `userFallback` error.
- **Clearer errors:** `timeout`, `unableToProcess`, `vendorError`, `keyNotAuthorized` and more,
  plus `nativeErrorCode` and `failedAttempts`.
- **Strong vs. weak biometrics** on `checkAvailability()`, and `openBiometricEnrollment()`.
- **Important fixes:** `revokeAllIdentities` no longer wipes other libraries' Keychain data on
  iOS/macOS, and a failed re-enrollment no longer deletes the old key.

Upgrading needs a small change or two. See [CHANGELOG.md](CHANGELOG.md#006).

## Example app

[`example/`](example) has one page each for presence checks, hardware keys and key management:

```bash
cd example && flutter run
```

## Learn more

- [Advanced guide](doc/advanced.md): every option, result field and error code, server-side
  formats and platform details
- [CHANGELOG.md](CHANGELOG.md)

## Contributing

Issues and pull requests are welcome on
[GitHub](https://github.com/devamitkumartiwari/local_biometric/issues).
For support or business inquiries, see the [web portal](https://hireamit.web.app/).

## License

MIT. See [LICENSE](LICENSE).
