## 0.0.6

### Breaking

* New `IdentityError` values: `timeout`, `unableToProcess`, `vendorError`,
  `securityUpdateRequired`, `promptError`, `keyNotAuthorized`, `userFallback`.
* `getIdentityStatus` / `listIdentityAliases` throw `PlatformException(notAvailable)` if the key
  store can't be read.
* `enrollIdentity` rejects reserved aliases (`default`, `LocalDefault`, `__default__`).
* iOS/macOS: `setInvalidatedByBiometricEnrollment` defaults to `true`.
* Windows: unsupported key options return `notSupported`.

### Added

* `decryptPayloadBytes()`, `withDecryptedBytes()`, `zeroizeBytes()`.
* `listIdentityAliases()`, `supportedKeySizes()`.
* Enrollment: `keySize` (RSA-3072, P-384 on Android), `requireHardwareBacked`,
  `unlockedDeviceRequired`, `attestationChallenge`.
* `securityLevel` and key details on `IdentityInfo`.
* `fallbackButtonText` on every prompt.
* `nativeErrorCode`, `failedAttempts`, strong/weak biometric status, `openBiometricEnrollment()`.
* Input validation before prompts.
* `LocalBiometric(api:)` for tests; Dart unit tests.

### Fixed

* Failed re-enrollment no longer deletes the existing key.
* iOS/macOS: `revokeAllIdentities` no longer wipes other Keychain data.
* Android: no-auth keys skip the prompt, real validity check, StrongBox → TEE fallback,
  input checked before prompting, hybrid files excluded from backup, no app theme changes.
* iOS/macOS: blank prompt crash, `cancelButtonText`, `stopAuthentication` code, passcode-less
  RSA identities.
* Windows: now builds; revoke, status, presence and availability work.
