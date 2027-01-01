import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/local_biometric_api.pigeon.dart',
    dartOptions: DartOptions(),
    kotlinOut:
        'android/src/main/kotlin/com/amit/local_biometric/LocalBiometricApi.kt',
    kotlinOptions: KotlinOptions(package: 'com.amit.local_biometric'),
    swiftOut:
        'ios/local_biometric/Sources/local_biometric/LocalBiometricApi.swift',
    swiftOptions: SwiftOptions(),
    cppSourceOut: 'windows/local_biometric_api.g.cpp',
    cppHeaderOut: 'windows/local_biometric_api.g.h',
    cppOptions: CppOptions(namespace: 'local_biometric'),
  ),
)
/// Standardized error codes for the plugin.
enum IdentityError {
  success,
  userCanceled,
  notAvailable,
  notEnrolled,
  lockedOut,
  lockedOutPermanent,
  keyNotFound,
  keyInvalidated,
  unknown,
  invalidInput,
  securityUpdateRequired,
  notSupported,
  systemCanceled,
  promptError,
  keyAlreadyExists,
  passcodeNotSet,

  /// A single authentication attempt failed (e.g. wrong fingerprint/face) but the operation is
  /// safe to retry immediately -- distinct from [lockedOut]/[lockedOutPermanent], which mean
  /// retrying won't help until the lockout clears. On iOS/macOS this maps to `LAError
  /// .authenticationFailed`. On Android, AndroidX `BiometricPrompt` reports a single failed
  /// attempt via the non-terminal `onAuthenticationFailed()` callback (the prompt stays open and
  /// the user can retry without the call completing at all) rather than any terminal error code
  /// this plugin currently surfaces a result for, so this case is expected to be rare in
  /// practice there -- see LocalBiometricErrorMapper.kt. Android instead reports those
  /// mismatches through `failedAttempts` on the result.
  authenticationFailed,

  /// The system could not display the authentication UI at all (e.g. the app was backgrounded at
  /// the moment the prompt would have appeared) -- distinct from [systemCanceled], which means a
  /// prompt that *was* showing got interrupted. Maps to `LAError.notInteractive` on iOS/macOS.
  notInteractive,

  /// The prompt gave up waiting for a biometric (e.g. a face scan that never matched). Safe to
  /// retry. Android only today (`BiometricPrompt.ERROR_TIMEOUT`, raw code 3).
  timeout,

  /// The sensor couldn't process the scan (e.g. a dirty sensor or poor lighting). Safe to retry.
  /// Android only today (`BiometricPrompt.ERROR_UNABLE_TO_PROCESS`, raw code 2).
  unableToProcess,

  /// A device-maker specific error. Some phones report face-unlock problems this way. Check `nativeErrorCode`/`error` on the result for details.
  /// Android only today (`BiometricPrompt.ERROR_VENDOR`, raw code 8).
  vendorError,

  /// The prompt reported success but the hardware key still refused to sign/decrypt (seen on some
  /// OEM phones). Distinct from [authenticationFailed] so it can be logged separately; apps can
  /// treat it the same way and ask the user to try again. Android only today.
  keyNotAuthorized,

  /// The user tapped the custom fallback button set with `fallbackButtonText` (for example
  /// "Use PIN instead"). Show your own alternative sign-in. Only returned when a
  /// `fallbackButtonText` was given and device credentials were not allowed.
  userFallback,
}

/// The type of authentication that was used.
enum IdentityAuthType { credential, biometric, unknown }

/// Types of biometric authentication supported.
enum IdentityBiometricType { face, fingerprint, iris, multiple, unavailable }

/// Biometric authentication strength level.
enum IdentityBiometricStrength { strong, weak }

/// The cryptographic algorithm to use.
enum IdentitySignatureType { rsa, ecdsa }

/// Output format for public keys.
enum IdentityKeyFormat { base64, pem, hex, raw }

/// Output format for cryptographic signatures.
enum IdentitySignatureFormat { base64, hex, raw }

/// Input format for encrypted payloads.
enum IdentityPayloadFormat { base64, hex, raw }

/// Status of the biometric identity.
enum IdentityStatus { valid, changed, unavailable }

/// Where an identity's private key lives.
enum IdentityKeySecurityLevel {
  /// A separate secure chip (Android StrongBox).
  strongBox,

  /// The processor's trusted execution environment (Android TEE).
  trustedEnvironment,

  /// Apple's Secure Enclave.
  secureEnclave,

  /// Secure hardware of a kind the platform doesn't name (Android below API 31).
  secureHardware,

  /// App memory. On iOS/macOS, RSA identities are software keys that the Secure Enclave wraps.
  software,
}

class IdentityAvailability {
  bool? canAuthenticate;
  bool? hasEnrolledBiometrics;

  /// The biometric *hardware* the device has. On Android this does not say which of them is
  /// strong enough for a hardware-key prompt (Android has no public API for that), so a phone with
  /// a weak face unlock lists [IdentityBiometricType.face] even though only the fingerprint can
  /// unlock a key. Use [hasStrongBiometric] to decide whether key-backed signing/decryption will
  /// work, and don't promise "Use Face" from this list alone.
  List<IdentityBiometricType?>? availableBiometrics;
  String? reason;

  /// A strong (class 3) biometric is enrolled and usable. Required for `enrollIdentity`,
  /// `signPayload` and `decryptPayload`. Always equal to [canAuthenticate] on iOS/macOS, where
  /// Face ID and Touch ID are both strong.
  bool? hasStrongBiometric;

  /// Any biometric, strong or weak, is enrolled and usable (enough for a `verifyPresence` call
  /// with `biometricStrength: weak`).
  bool? hasWeakBiometric;

  /// Only a weak biometric is usable (typically face unlock with no fingerprint enrolled). Ask the
  /// user to add a fingerprint, e.g. with `openBiometricEnrollment`. Always `false` on iOS/macOS.
  bool? weakOnly;
}

class IdentityEnrollmentResult {
  String? publicKey;
  Uint8List? publicKeyBytes;
  String? error;
  IdentityError? code;
  String? algorithm;
  int? keySize;
  String? decryptingPublicKey;
  String? decryptingAlgorithm;
  int? decryptingKeySize;
  bool? isHybridMode;
  IdentityAuthType? authenticationType;

  /// The platform's own error code, for logging codes the plugin doesn't map yet. On Android the
  /// raw `BiometricPrompt` error code (e.g. `"8"` for `ERROR_VENDOR`) or the exception class name;
  /// on iOS/macOS the `LAError`/`OSStatus` code.
  String? nativeErrorCode;

  /// How many non-matching fingers/faces the user presented before this call finished. Android
  /// only (from `BiometricPrompt`'s `onAuthenticationFailed`); `null` elsewhere. The system
  /// already enforces its own lockout, so apps shouldn't run a separate attempt counter.
  int? failedAttempts;

  /// Android only: the key attestation certificate chain (DER, leaf first), when
  /// `IdentityEnrollmentConfig.attestationChallenge` was set. `null` on other platforms, or when
  /// no challenge was given.
  List<Uint8List>? attestationCertificateChain;

  /// Where the private key lives. `null` when the platform can't tell (Windows).
  IdentityKeySecurityLevel? securityLevel;
}

class IdentitySignatureResult {
  String? signature;
  Uint8List? signatureBytes;
  String? publicKey;
  String? error;
  IdentityError? code;
  String? algorithm;
  int? keySize;
  IdentityAuthType? authenticationType;

  /// The platform's own error code, for logging codes the plugin doesn't map yet. On Android the
  /// raw `BiometricPrompt` error code (e.g. `"8"` for `ERROR_VENDOR`) or the exception class name;
  /// on iOS/macOS the `LAError`/`OSStatus` code.
  String? nativeErrorCode;

  /// How many non-matching fingers/faces the user presented before this call finished. Android
  /// only (from `BiometricPrompt`'s `onAuthenticationFailed`); `null` elsewhere. The system
  /// already enforces its own lockout, so apps shouldn't run a separate attempt counter.
  int? failedAttempts;
}

class IdentityDecryptResult {
  String? decryptedData;

  /// The plaintext bytes. Always set on success, by both `decryptPayload` and
  /// `decryptPayloadBytes`. [decryptedData] is only set by `decryptPayload`.
  Uint8List? decryptedBytes;
  String? error;
  IdentityError? code;
  IdentityAuthType? authenticationType;

  /// The platform's own error code, for logging codes the plugin doesn't map yet. On Android the
  /// raw `BiometricPrompt` error code (e.g. `"8"` for `ERROR_VENDOR`) or the exception class name;
  /// on iOS/macOS the `LAError`/`OSStatus` code.
  String? nativeErrorCode;

  /// How many non-matching fingers/faces the user presented before this call finished. Android
  /// only (from `BiometricPrompt`'s `onAuthenticationFailed`); `null` elsewhere. The system
  /// already enforces its own lockout, so apps shouldn't run a separate attempt counter.
  int? failedAttempts;
}

class IdentityInfo {
  bool? exists;
  bool? isValid;
  String? algorithm;
  int? keySize;
  bool? isHybridMode;
  String? publicKey;
  String? decryptingPublicKey;
  String? decryptingAlgorithm;
  int? decryptingKeySize;

  /// Where the private key lives. `null` when the platform can't tell (Windows).
  IdentityKeySecurityLevel? securityLevel;

  /// Whether using the key needs a biometric or device-credential prompt. `null` if unknown
  /// (identities created before 0.0.6 on iOS/macOS, or Windows, where it's always required).
  bool? requiresAuthentication;

  /// Whether enrolling a new biometric invalidates the key. `null` if unknown.
  bool? invalidatedByBiometricEnrollment;

  /// Whether the device passcode/PIN/pattern can unlock the key. `null` if unknown (Android
  /// below API 30, identities created before 0.0.6 on iOS/macOS).
  bool? allowsDeviceCredentials;

  /// Android only: the attestation certificate chain (DER, leaf first) if the key was created with
  /// an `attestationChallenge`, otherwise `null`.
  List<Uint8List>? attestationCertificateChain;
}

class IdentityEnrollmentConfig {
  IdentitySignatureType? signatureType;
  bool? enforceBiometric;
  bool? setInvalidatedByBiometricEnrollment;
  bool? useDeviceCredentials;
  bool? enableDecryption;
  String? promptSubtitle;
  String? promptDescription;
  String? cancelButtonText;
  bool? failIfExists;

  /// WARNING -- security-model change: when `false`, the generated key requires NO biometric or
  /// device-credential gating to sign/decrypt with it ("device has the key" binding only, not
  /// "user is present"). Defaults to `true` (today's behavior: every operation is biometric/
  /// credential-gated) when unset. When `false`, [setInvalidatedByBiometricEnrollment] has no
  /// effect (a key with no auth requirement can't be "invalidated by re-enrollment" in the same
  /// sense). Intended for background/silent operations (e.g. periodic device-attestation pings)
  /// where prompting every time is undesirable -- do not use this as a default for anything that
  /// signs/decrypts user-facing or security-sensitive data.
  bool? requireAuthentication;

  /// If an app-backgrounding interruption cancels the prompt this call would have shown, retry
  /// the ENTIRE operation from scratch on foreground rather than failing with `systemCanceled`.
  /// "From scratch" is deliberate: a retried enrollIdentity call is not resuming a half-created
  /// key, it starts over. Defaults to `false` (today's behavior) when unset. No effect on Windows.
  bool? persistAcrossBackgrounding;

  /// Key size in bits. RSA: 2048 (default) or 3072. ECDSA: 256 (default) or 384 (Android only;
  /// the Secure Enclave only has P-256). A size the platform can't create returns `notSupported`
  /// before any prompt. See `supportedKeySizes`.
  int? keySize;

  /// Refuse to create the identity unless its private key lives in secure hardware (StrongBox,
  /// TEE or Secure Enclave). Returns `notSupported` otherwise: always for RSA on iOS/macOS (a
  /// software key wrapped by the Secure Enclave) and always on Windows (the plugin can't confirm
  /// TPM backing). Defaults to `false`.
  bool? requireHardwareBacked;

  /// Only allow using the key while the device is unlocked. Android API 28+
  /// (`setUnlockedDeviceRequired`; `notSupported` below 28). On iOS/macOS, keys that need
  /// authentication already require an unlocked device; this option also restricts keys created
  /// with `requireAuthentication: false`. `notSupported` on Windows. Defaults to `false`.
  bool? unlockedDeviceRequired;

  /// Android only: a server-issued, single-use challenge to embed in a key attestation
  /// certificate chain, returned in `IdentityEnrollmentResult.attestationCertificateChain`.
  /// Ignored on other platforms (the chain is `null` there).
  Uint8List? attestationChallenge;

  /// Label for a fallback button (for example "Use PIN instead") on the enrollment prompt shown
  /// by `enforceBiometric`. Tapping it returns `IdentityError.userFallback`. Ignored when
  /// device credentials are allowed, and on Windows.
  String? fallbackButtonText;
}

class IdentitySignatureConfig {
  String? promptSubtitle;
  String? promptDescription;
  String? cancelButtonText;
  bool? allowDeviceCredentials;

  /// See [IdentityEnrollmentConfig.persistAcrossBackgrounding]. For signing, "from scratch" means
  /// the whole signPayload/signPayloadBytes call -- including re-acquiring the platform crypto
  /// handle (e.g. Android's `Cipher`/`Signature` `CryptoObject`, which is not safely resumable
  /// after a backgrounding interruption) -- is retried, not silently resumed. Defaults to `false`.
  bool? persistAcrossBackgrounding;

  /// See [IdentityEnrollmentConfig.fallbackButtonText].
  String? fallbackButtonText;
}

class IdentityDecryptConfig {
  String? promptSubtitle;
  String? promptDescription;
  String? cancelButtonText;
  bool? allowDeviceCredentials;

  /// See [IdentitySignatureConfig.persistAcrossBackgrounding]; same "retry the whole decrypt call
  /// from scratch" semantic applies here. Defaults to `false`.
  bool? persistAcrossBackgrounding;

  /// See [IdentityEnrollmentConfig.fallbackButtonText].
  String? fallbackButtonText;
}

class PresencePromptConfig {
  String? subtitle;
  String? promptDescription;
  String? cancelButtonText;
  bool? allowDeviceCredentials;
  IdentityBiometricStrength? biometricStrength;

  /// See [IdentityEnrollmentConfig.persistAcrossBackgrounding]. For a presence check this simply
  /// means the prompt reappears and the original call resolves once the user completes it --
  /// there is no crypto operation to worry about resuming. Defaults to `false`.
  bool? persistAcrossBackgrounding;

  /// Android only: forces an explicit user confirmation step after a passive biometric match
  /// (e.g. passive Face Unlock), so presence can't be confirmed without an active user gesture.
  /// Maps to `BiometricPrompt.PromptInfo.Builder.setConfirmationRequired`. No effect on iOS/macOS
  /// (LocalAuthentication has no equivalent flag) or Windows. Defaults to `false`/unset, which
  /// preserves today's behavior.
  bool? sensitiveTransaction;

  /// See [IdentityEnrollmentConfig.fallbackButtonText].
  String? fallbackButtonText;
}

class PresencePromptResult {
  bool? success;
  String? error;
  IdentityError? code;
  IdentityAuthType? authenticationType;

  /// The platform's own error code, for logging codes the plugin doesn't map yet. On Android the
  /// raw `BiometricPrompt` error code (e.g. `"8"` for `ERROR_VENDOR`) or the exception class name;
  /// on iOS/macOS the `LAError`/`OSStatus` code.
  String? nativeErrorCode;

  /// How many non-matching fingers/faces the user presented before this call finished. Android
  /// only (from `BiometricPrompt`'s `onAuthenticationFailed`); `null` elsewhere. The system
  /// already enforces its own lockout, so apps shouldn't run a separate attempt counter.
  int? failedAttempts;
}

@HostApi()
abstract class LocalBiometricApi {
  @async
  IdentityAvailability checkAvailability();

  @async
  IdentityEnrollmentResult enrollIdentity(
    String? keyAlias,
    IdentityEnrollmentConfig? config,
    IdentityKeyFormat keyFormat,
    String? promptMessage,
  );

  @async
  IdentitySignatureResult signPayload(
    String payload,
    String? keyAlias,
    IdentitySignatureConfig? config,
    IdentitySignatureFormat signatureFormat,
    IdentityKeyFormat keyFormat,
    String? promptMessage,
  );

  @async
  IdentitySignatureResult signPayloadBytes(
    Uint8List payload,
    String? keyAlias,
    IdentitySignatureConfig? config,
    IdentitySignatureFormat signatureFormat,
    IdentityKeyFormat keyFormat,
    String? promptMessage,
  );

  @async
  IdentityDecryptResult decryptPayload(
    String payload,
    String? keyAlias,
    IdentityPayloadFormat payloadFormat,
    IdentityDecryptConfig? config,
    String? promptMessage,
  );

  @async
  bool revokeIdentity(String? keyAlias);

  @async
  bool revokeAllIdentities();

  @async
  IdentityInfo getIdentityStatus(
    String? keyAlias,
    bool checkValidity,
    IdentityKeyFormat keyFormat,
  );

  @async
  PresencePromptResult verifyPresence(
    String promptMessage,
    PresencePromptConfig? config,
  );

  @async
  bool isDeviceSecure();

  @async
  void acknowledgeIdentityChange();

  /// Cancels whatever biometric/credential prompt is currently in flight (from any of the
  /// prompt-issuing methods above), if any. Returns `true` if a prompt was actually canceled,
  /// `false` if none was in flight or cancellation isn't supported on this platform (not
  /// supported on Windows).
  @async
  bool stopAuthentication();

  /// Opens the system screen where the user can enroll a biometric of at least [strength]
  /// (Android). Falls back to fingerprint enrollment, then the security settings screen, on
  /// older Android versions. Returns `true` if a screen was opened; always `false` on
  /// iOS/macOS/Windows, which have no public API for this.
  @async
  bool openBiometricEnrollment(IdentityBiometricStrength strength);

  /// Like `decryptPayload`, but takes the ciphertext as bytes and returns the plaintext only as
  /// bytes (`IdentityDecryptResult.decryptedBytes`), so binary plaintext isn't mangled by UTF-8
  /// decoding.
  @async
  IdentityDecryptResult decryptPayloadBytes(
    Uint8List payload,
    String? keyAlias,
    IdentityDecryptConfig? config,
    String? promptMessage,
  );

  /// The aliases of every identity this plugin created on this device. The default identity
  /// (created with a `null` alias) is listed as `null`.
  @async
  List<String?> listIdentityAliases();

  /// The key sizes `enrollIdentity` can create for [type] on this device, in bits.
  @async
  List<int> supportedKeySizes(IdentitySignatureType type);
}
