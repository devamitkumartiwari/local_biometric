import 'dart:convert';

/// Input checks shared by every platform, run in Dart before any native call so that invalid
/// input returns `IdentityError.invalidInput` without showing a prompt.
///
/// Returns `null` when the input is fine, otherwise a message for the result's `error` field.
class LocalBiometricInputValidation {
  LocalBiometricInputValidation._();

  /// Longest prompt text (title, subtitle, description or button label), in UTF-16 code units.
  static const int maxPromptLength = 512;

  /// Largest payload accepted by signing and decryption, in bytes (16 MiB). For a `String`
  /// payload this is measured before decoding (the text's UTF-8 length).
  static const int maxPayloadBytes = 16 * 1024 * 1024;

  /// Longest alias `enrollIdentity` accepts, in UTF-8 bytes.
  static const int maxAliasBytes = 128;

  /// Aliases `enrollIdentity` refuses. Each one already names the default identity (a `null`
  /// alias) on some platform: `default` on Android/iOS/macOS, `LocalDefault` and `__default__`
  /// on Windows. Creating one would silently share a key with the default identity.
  static const Set<String> reservedAliases = {
    'default',
    'LocalDefault',
    '__default__',
  };

  /// Checks an alias for `enrollIdentity`. Other calls accept any alias, so identities created
  /// by earlier versions under names these rules now refuse keep working.
  static String? validateNewAlias(String? alias) {
    if (alias == null) return null;
    if (alias.trim().isEmpty) {
      return 'keyAlias must not be empty or whitespace only';
    }
    if (alias.trim() != alias) {
      return 'keyAlias must not start or end with whitespace';
    }
    if (utf8.encode(alias).length > maxAliasBytes) {
      return 'keyAlias must be at most $maxAliasBytes UTF-8 bytes';
    }
    if (alias == '.' || alias == '..') {
      return 'keyAlias must not be "." or ".."';
    }
    if (reservedAliases.contains(alias)) {
      return 'keyAlias "$alias" is reserved for the default identity; pass null instead';
    }
    for (final unit in alias.runes) {
      if (unit == 0x2F || unit == 0x5C) {
        return 'keyAlias must not contain "/" or "\\"';
      }
      if (_isControl(unit) || _isBidiControl(unit)) {
        return 'keyAlias must not contain control or bidirectional formatting characters';
      }
    }
    return null;
  }

  /// Checks one piece of prompt text. A `null` or blank value is fine: the platform shows its
  /// default text. [allowLineBreaks] is for the subtitle and description; titles and button
  /// labels must be one line.
  static String? validatePromptText(
    String? text,
    String field, {
    bool allowLineBreaks = false,
  }) {
    if (text == null) return null;
    if (text.length > maxPromptLength) {
      return '$field must be at most $maxPromptLength characters';
    }
    for (final unit in text.runes) {
      if (allowLineBreaks && unit == 0x0A) continue;
      if (_isControl(unit)) {
        return allowLineBreaks
            ? '$field must not contain control characters other than "\\n"'
            : '$field must not contain line breaks or control characters';
      }
      // Direction marks (LRM, RLM, ALM) are allowed: localized Arabic, Hebrew and Persian text
      // uses them. Overrides, embeddings and isolates can make a prompt read differently from
      // what it says, so they aren't.
      if (_isBidiControl(unit)) {
        return '$field must not contain bidirectional overrides, embeddings or isolates';
      }
    }
    return null;
  }

  /// Checks several prompt fields at once; returns the first problem.
  static String? validatePrompts({
    String? promptMessage,
    String? subtitle,
    String? description,
    String? cancelButtonText,
    String? fallbackButtonText,
  }) {
    return validatePromptText(promptMessage, 'promptMessage') ??
        validatePromptText(subtitle, 'subtitle', allowLineBreaks: true) ??
        validatePromptText(
          description,
          'promptDescription',
          allowLineBreaks: true,
        ) ??
        validatePromptText(cancelButtonText, 'cancelButtonText') ??
        validatePromptText(fallbackButtonText, 'fallbackButtonText');
  }

  /// Checks a byte payload's size.
  static String? validatePayloadLength(int length) {
    if (length > maxPayloadBytes) {
      return 'payload must be at most $maxPayloadBytes bytes';
    }
    return null;
  }

  /// Checks a text payload's size, as UTF-8.
  static String? validateTextPayload(String payload) {
    // Every UTF-16 code unit is at most 3 UTF-8 bytes, so most payloads skip the encode.
    if (payload.length * 3 <= maxPayloadBytes) return null;
    return validatePayloadLength(utf8.encode(payload).length);
  }

  /// Checks the key size requested in an enrollment config. The platform decides which sizes
  /// it supports (see `supportedKeySizes`); this only rejects values that can't be a key size.
  static String? validateKeySize(int? keySize) {
    if (keySize == null) return null;
    if (keySize <= 0) return 'keySize must be positive';
    return null;
  }

  // C0 controls, DEL and C1 controls.
  static bool _isControl(int rune) =>
      rune < 0x20 || (rune >= 0x7F && rune <= 0x9F);

  // U+202A–U+202E (embeddings and overrides), U+2066–U+2069 (isolates).
  static bool _isBidiControl(int rune) =>
      (rune >= 0x202A && rune <= 0x202E) || (rune >= 0x2066 && rune <= 0x2069);
}
