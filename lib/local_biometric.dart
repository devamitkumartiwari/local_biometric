import 'dart:async';

import 'package:flutter/services.dart';
import 'package:meta/meta.dart';

import 'local_biometric_api.pigeon.dart';
import 'src/input_validation.dart';

export 'local_biometric_api.pigeon.dart';
export 'src/identity_error_extensions.dart';
export 'src/input_validation.dart' show LocalBiometricInputValidation;

/// A robust, efficient, and performant local biometric identity plugin for Flutter.
///
/// This plugin provides secure biometric authentication with support for
/// cryptographic signatures (RSA/ECDSA) using the Secure Enclave (iOS) and Keystore (Android).
class LocalBiometric {
  /// Creates the plugin's entry point.
  ///
  /// [api] replaces the platform channel, for tests: subclass [LocalBiometricApi] and override
  /// the methods your test calls.
  LocalBiometric({@visibleForTesting LocalBiometricApi? api})
    : _api = api ?? LocalBiometricApi();

  final LocalBiometricApi _api;
  static const EventChannel _eventChannel = EventChannel(
    'com.amit.local_biometric/changes',
  );

  /// Stream of identity status changes.
  ///
  /// Emits a new [IdentityStatus] when the system biometrics state changes
  /// (e.g. new biometrics enrolled).
  Stream<IdentityStatus> get onIdentityChanged {
    return _eventChannel.receiveBroadcastStream().map((event) {
      // A switch expression (rather than positional `IdentityStatus.values[event as int]`
      // indexing) tolerates native/Dart plugin version skew gracefully: an out-of-range or
      // unrecognized raw value falls back to `unavailable` instead of throwing a
      // RangeError that would kill the stream subscription.
      return switch (event as int) {
        0 => IdentityStatus.valid,
        1 => IdentityStatus.changed,
        2 => IdentityStatus.unavailable,
        _ => IdentityStatus.unavailable,
      };
    });
  }

  /// Checks if the device supports biometric authentication and if biometrics are enrolled.
  Future<IdentityAvailability> checkAvailability() => _api.checkAvailability();

  /// Enrolls a new secure identity protected by biometrics.
  ///
  /// Creates a persistent key pair in secure hardware (Secure Enclave/StrongBox).
  /// [keyAlias] is a unique identifier for the identity.
  /// [config] allows customizing the enrollment behavior (algorithm, biometric enforcement, etc).
  ///
  /// Returns [IdentityError.invalidInput] without prompting for an alias that is empty,
  /// whitespace-only, padded with whitespace, longer than 128 UTF-8 bytes, `.` or `..`, contains
  /// `/`, `\`, control or bidirectional formatting characters, or is one of
  /// [LocalBiometricInputValidation.reservedAliases]. Identities created by earlier versions
  /// under such names keep working with every other call.
  Future<IdentityEnrollmentResult> enrollIdentity({
    String? keyAlias,
    IdentityEnrollmentConfig? config,
    IdentityKeyFormat keyFormat = IdentityKeyFormat.base64,
    String? promptMessage,
  }) async {
    final invalid =
        LocalBiometricInputValidation.validateNewAlias(keyAlias) ??
        LocalBiometricInputValidation.validateKeySize(config?.keySize) ??
        LocalBiometricInputValidation.validatePrompts(
          promptMessage: promptMessage,
          subtitle: config?.promptSubtitle,
          description: config?.promptDescription,
          cancelButtonText: config?.cancelButtonText,
          fallbackButtonText: config?.fallbackButtonText,
        );
    if (invalid != null) {
      return IdentityEnrollmentResult(
        code: IdentityError.invalidInput,
        error: invalid,
      );
    }
    return _api.enrollIdentity(keyAlias, config, keyFormat, promptMessage);
  }

  /// Signs a string payload using an enrolled identity.
  ///
  /// This operation typically triggers a biometric prompt.
  /// [payload] is the data to be signed.
  /// [keyAlias] must match the alias used during enrollment.
  Future<IdentitySignatureResult> signPayload({
    required String payload,
    String? keyAlias,
    IdentitySignatureConfig? config,
    IdentitySignatureFormat signatureFormat = IdentitySignatureFormat.base64,
    IdentityKeyFormat keyFormat = IdentityKeyFormat.base64,
    String? promptMessage,
  }) async {
    final invalid =
        LocalBiometricInputValidation.validateTextPayload(payload) ??
        _signPromptProblem(config, promptMessage);
    if (invalid != null) {
      return IdentitySignatureResult(
        code: IdentityError.invalidInput,
        error: invalid,
      );
    }
    return _api.signPayload(
      payload,
      keyAlias,
      config,
      signatureFormat,
      keyFormat,
      promptMessage,
    );
  }

  /// Signs raw bytes using an enrolled identity.
  ///
  /// This operation typically triggers a biometric prompt.
  /// [payload] are the bytes to be signed.
  /// [keyAlias] must match the alias used during enrollment.
  Future<IdentitySignatureResult> signPayloadBytes({
    required Uint8List payload,
    String? keyAlias,
    IdentitySignatureConfig? config,
    IdentitySignatureFormat signatureFormat = IdentitySignatureFormat.base64,
    IdentityKeyFormat keyFormat = IdentityKeyFormat.base64,
    String? promptMessage,
  }) async {
    final invalid =
        LocalBiometricInputValidation.validatePayloadLength(payload.length) ??
        _signPromptProblem(config, promptMessage);
    if (invalid != null) {
      return IdentitySignatureResult(
        code: IdentityError.invalidInput,
        error: invalid,
      );
    }
    return _api.signPayloadBytes(
      payload,
      keyAlias,
      config,
      signatureFormat,
      keyFormat,
      promptMessage,
    );
  }

  String? _signPromptProblem(
    IdentitySignatureConfig? config,
    String? promptMessage,
  ) => LocalBiometricInputValidation.validatePrompts(
    promptMessage: promptMessage,
    subtitle: config?.promptSubtitle,
    description: config?.promptDescription,
    cancelButtonText: config?.cancelButtonText,
    fallbackButtonText: config?.fallbackButtonText,
  );

  String? _decryptPromptProblem(
    IdentityDecryptConfig? config,
    String? promptMessage,
  ) => LocalBiometricInputValidation.validatePrompts(
    promptMessage: promptMessage,
    subtitle: config?.promptSubtitle,
    description: config?.promptDescription,
    cancelButtonText: config?.cancelButtonText,
    fallbackButtonText: config?.fallbackButtonText,
  );

  /// Decrypts a payload that was encrypted using the public key of an enrolled identity.
  ///
  /// Note: Support for decryption depends on the chosen algorithm and platform.
  /// The plaintext is returned as UTF-8 text in [IdentityDecryptResult.decryptedData], and also
  /// as bytes in [IdentityDecryptResult.decryptedBytes]. For binary plaintext use
  /// [decryptPayloadBytes].
  Future<IdentityDecryptResult> decryptPayload({
    required String payload,
    String? keyAlias,
    IdentityPayloadFormat payloadFormat = IdentityPayloadFormat.base64,
    IdentityDecryptConfig? config,
    String? promptMessage,
  }) async {
    final invalid =
        LocalBiometricInputValidation.validateTextPayload(payload) ??
        _decryptPromptProblem(config, promptMessage);
    if (invalid != null) {
      return IdentityDecryptResult(
        code: IdentityError.invalidInput,
        error: invalid,
      );
    }
    return _api.decryptPayload(
      payload,
      keyAlias,
      payloadFormat,
      config,
      promptMessage,
    );
  }

  /// Decrypts a binary ciphertext and returns the plaintext as bytes only, in
  /// [IdentityDecryptResult.decryptedBytes].
  ///
  /// Use [withDecryptedBytes] to have the plaintext overwritten once you're done with it.
  Future<IdentityDecryptResult> decryptPayloadBytes({
    required Uint8List payload,
    String? keyAlias,
    IdentityDecryptConfig? config,
    String? promptMessage,
  }) async {
    final invalid =
        LocalBiometricInputValidation.validatePayloadLength(payload.length) ??
        _decryptPromptProblem(config, promptMessage);
    if (invalid != null) {
      return IdentityDecryptResult(
        code: IdentityError.invalidInput,
        error: invalid,
      );
    }
    final result = await _api.decryptPayloadBytes(
      payload,
      keyAlias,
      config,
      promptMessage,
    );
    // The channel hands back a view of its reply buffer; a copy is what the caller can safely
    // overwrite with [zeroizeBytes].
    final bytes = result.decryptedBytes;
    if (bytes != null) result.decryptedBytes = Uint8List.fromList(bytes);
    return result;
  }

  /// Decrypts with [decryptPayloadBytes], passes the plaintext to [use], and overwrites it with
  /// zeros once [use] completes or throws.
  ///
  /// Returns whatever [use] returns, or `null` without calling it when decryption fails; pass
  /// [onError] to see the failed result. Clearing is best effort: it can't erase copies made
  /// elsewhere, such as by the platform channel or by your own code inside [use].
  Future<T?> withDecryptedBytes<T>({
    required Uint8List payload,
    required FutureOr<T> Function(Uint8List plaintext) use,
    String? keyAlias,
    IdentityDecryptConfig? config,
    String? promptMessage,
    void Function(IdentityDecryptResult failure)? onError,
  }) async {
    final result = await decryptPayloadBytes(
      payload: payload,
      keyAlias: keyAlias,
      config: config,
      promptMessage: promptMessage,
    );
    final bytes = result.decryptedBytes;
    if (result.code != IdentityError.success || bytes == null) {
      onError?.call(result);
      return null;
    }
    try {
      return await use(bytes);
    } finally {
      zeroizeBytes(bytes);
    }
  }

  /// Overwrites [bytes] with zeros, for example a plaintext from [decryptPayloadBytes].
  ///
  /// Best effort: Dart can't erase copies made elsewhere.
  static void zeroizeBytes(Uint8List bytes) =>
      bytes.fillRange(0, bytes.length, 0);

  /// The aliases of every identity this plugin created on this device. The default identity
  /// (created with a `null` alias) is listed as `null`.
  ///
  /// Throws a [PlatformException] with code `notAvailable` when the key store can't be read
  /// right now. Retry before treating identities as missing. On Windows, identities created
  /// before 0.0.6 appear only after they are used once (signed with, or status checked).
  Future<List<String?>> listIdentityAliases() => _api.listIdentityAliases();

  /// The key sizes [enrollIdentity] can create for [type] on this device, in bits
  /// (`IdentityEnrollmentConfig.keySize`). Empty when [type] isn't supported at all (ECDSA on
  /// Windows).
  Future<List<int>> supportedKeySizes(IdentitySignatureType type) =>
      _api.supportedKeySizes(type);

  /// Revokes (deletes) a specific enrolled identity. Returns `true` when no identity is left
  /// under [keyAlias].
  Future<bool> revokeIdentity({String? keyAlias}) =>
      _api.revokeIdentity(keyAlias);

  /// Revokes (deletes) all enrolled identities created by this plugin, and nothing else in the
  /// app's key store. Returns `false` when something could not be deleted.
  Future<bool> revokeAllIdentities() => _api.revokeAllIdentities();

  /// Returns the current status and metadata of an enrolled identity.
  ///
  /// If [checkValidity] is true, it checks without prompting whether the key is still usable (for
  /// example, not invalidated by a newly enrolled biometric). Without it, [IdentityInfo.isValid]
  /// is `true` for any existing identity.
  ///
  /// Throws a [PlatformException] with code `notAvailable` when the key store can't be read
  /// right now, rather than reporting the identity as missing. Retry before re-enrolling.
  Future<IdentityInfo> getIdentityStatus({
    String? keyAlias,
    bool checkValidity = false,
    IdentityKeyFormat keyFormat = IdentityKeyFormat.base64,
  }) => _api.getIdentityStatus(keyAlias, checkValidity, keyFormat);

  /// Performs a simple biometric presence check without using cryptographic keys.
  ///
  /// [promptMessage] is the message shown in the biometric dialog.
  /// [config] allows enabling passcode fallback and setting biometric strength.
  Future<PresencePromptResult> verifyPresence({
    required String promptMessage,
    PresencePromptConfig? config,
  }) async {
    final invalid = LocalBiometricInputValidation.validatePrompts(
      promptMessage: promptMessage,
      subtitle: config?.subtitle,
      description: config?.promptDescription,
      cancelButtonText: config?.cancelButtonText,
      fallbackButtonText: config?.fallbackButtonText,
    );
    if (invalid != null) {
      return PresencePromptResult(
        success: false,
        code: IdentityError.invalidInput,
        error: invalid,
      );
    }
    return _api.verifyPresence(promptMessage, config);
  }

  /// Returns true if the device has a secure lock (passcode, pattern, or biometrics) enabled.
  /// On Windows: whether Windows Hello is set up.
  Future<bool> isDeviceSecure() => _api.isDeviceSecure();

  /// Acknowledges an identity status change reported by [onIdentityChanged].
  Future<void> acknowledgeIdentityChange() => _api.acknowledgeIdentityChange();

  /// Cancels whatever biometric/credential prompt is currently in flight, if any.
  ///
  /// Returns `true` if a prompt was actually canceled, `false` if none was in flight or
  /// cancellation isn't supported on this platform (not supported on Windows).
  Future<bool> stopAuthentication() => _api.stopAuthentication();

  /// Opens the system screen where the user can enroll a biometric of at least [strength].
  ///
  /// Useful when [IdentityAvailability.weakOnly] is `true` (for example face unlock with no
  /// fingerprint), since key-backed operations need a strong biometric. On Android it opens the
  /// biometric enrollment screen, or the fingerprint enrollment or security settings screen on
  /// older versions. Returns `true` if a screen was opened; always `false` on iOS, macOS and
  /// Windows, which have no public API for this.
  Future<bool> openBiometricEnrollment({
    IdentityBiometricStrength strength = IdentityBiometricStrength.strong,
  }) => _api.openBiometricEnrollment(strength);
}
