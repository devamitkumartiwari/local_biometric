import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:local_biometric/local_biometric.dart';

/// Records which native calls were made, so tests can assert that invalid input never reaches
/// the platform (and so never shows a prompt).
class FakeApi extends LocalBiometricApi {
  final List<String> calls = [];
  Uint8List plaintext = Uint8List.fromList([1, 2, 3, 4]);

  @override
  Future<IdentityEnrollmentResult> enrollIdentity(
    String? keyAlias,
    IdentityEnrollmentConfig? config,
    IdentityKeyFormat keyFormat,
    String? promptMessage,
  ) async {
    calls.add('enrollIdentity');
    return IdentityEnrollmentResult(code: IdentityError.success);
  }

  @override
  Future<IdentitySignatureResult> signPayload(
    String payload,
    String? keyAlias,
    IdentitySignatureConfig? config,
    IdentitySignatureFormat signatureFormat,
    IdentityKeyFormat keyFormat,
    String? promptMessage,
  ) async {
    calls.add('signPayload');
    return IdentitySignatureResult(code: IdentityError.success);
  }

  @override
  Future<PresencePromptResult> verifyPresence(
    String promptMessage,
    PresencePromptConfig? config,
  ) async {
    calls.add('verifyPresence');
    return PresencePromptResult(success: true, code: IdentityError.success);
  }

  @override
  Future<IdentityDecryptResult> decryptPayloadBytes(
    Uint8List payload,
    String? keyAlias,
    IdentityDecryptConfig? config,
    String? promptMessage,
  ) async {
    calls.add('decryptPayloadBytes');
    return IdentityDecryptResult(
      code: IdentityError.success,
      decryptedBytes: plaintext,
    );
  }
}

void main() {
  late FakeApi api;
  late LocalBiometric plugin;

  setUp(() {
    api = FakeApi();
    plugin = LocalBiometric(api: api);
  });

  group('enrollIdentity alias checks', () {
    for (final alias in [
      '',
      '   ',
      ' padded',
      '.',
      '..',
      '../escape',
      r'a\b',
      'nul\u0000',
      'line\nbreak',
      'rtl\u202Eoverride',
      'default',
      'LocalDefault',
      '__default__',
      'x' * 129,
    ]) {
      test('rejects ${Uri.encodeComponent(alias)}', () async {
        final r = await plugin.enrollIdentity(keyAlias: alias);
        expect(r.code, IdentityError.invalidInput);
        expect(api.calls, isEmpty);
      });
    }

    for (final alias in [
      null,
      'user_42',
      'com.example.login',
      'Ünïcödé',
      'x' * 128,
    ]) {
      test('accepts $alias', () async {
        final r = await plugin.enrollIdentity(keyAlias: alias);
        expect(r.code, IdentityError.success);
        expect(api.calls, ['enrollIdentity']);
      });
    }

    test('other calls still accept legacy aliases', () async {
      final r = await plugin.signPayload(payload: 'x', keyAlias: 'default');
      expect(r.code, IdentityError.success);
    });
  });

  group('prompt checks', () {
    test('rejects a line break in the title', () async {
      final r = await plugin.verifyPresence(promptMessage: 'Sign\nin');
      expect(r.code, IdentityError.invalidInput);
      expect(r.success, isFalse);
      expect(api.calls, isEmpty);
    });

    test('allows a line break in the description', () async {
      final r = await plugin.verifyPresence(
        promptMessage: 'Sign in',
        config: PresencePromptConfig(promptDescription: 'Line one\nLine two'),
      );
      expect(r.code, IdentityError.success);
    });

    test('allows direction marks used by RTL translations', () async {
      final r = await plugin.verifyPresence(
        promptMessage: 'ادفع \u200F100 ر.س',
      );
      expect(r.code, IdentityError.success);
    });

    test('rejects an isolate in a button label', () async {
      final r = await plugin.signPayload(
        payload: 'x',
        config: IdentitySignatureConfig(cancelButtonText: 'Cancel\u2066'),
      );
      expect(r.code, IdentityError.invalidInput);
    });

    test('rejects an overlong fallback label', () async {
      final r = await plugin.enrollIdentity(
        config: IdentityEnrollmentConfig(fallbackButtonText: 'x' * 513),
      );
      expect(r.code, IdentityError.invalidInput);
    });

    test('a blank prompt is passed through for the platform default', () async {
      final r = await plugin.verifyPresence(promptMessage: '');
      expect(r.code, IdentityError.success);
    });
  });

  group('payload size', () {
    test('rejects a byte payload over 16 MiB without a native call', () async {
      final r = await plugin.decryptPayloadBytes(
        payload: Uint8List(LocalBiometricInputValidation.maxPayloadBytes + 1),
      );
      expect(r.code, IdentityError.invalidInput);
      expect(api.calls, isEmpty);
    });
  });

  group('decrypted bytes', () {
    test('decryptPayloadBytes returns a copy the caller owns', () async {
      final r = await plugin.decryptPayloadBytes(payload: Uint8List(1));
      expect(r.decryptedBytes, [1, 2, 3, 4]);
      LocalBiometric.zeroizeBytes(r.decryptedBytes!);
      expect(api.plaintext, [1, 2, 3, 4]);
    });

    test(
      'withDecryptedBytes zeroizes after use, even when it throws',
      () async {
        Uint8List? seen;
        await expectLater(
          plugin.withDecryptedBytes<void>(
            payload: Uint8List(1),
            use: (bytes) {
              seen = bytes;
              expect(bytes, [1, 2, 3, 4]);
              throw StateError('boom');
            },
          ),
          throwsStateError,
        );
        expect(seen, [0, 0, 0, 0]);
      },
    );
  });

  test('userFallback is not a retry case', () {
    expect(IdentityError.userFallback.isRecoverable, isFalse);
    expect(IdentityError.userFallback.userMessage, isNotEmpty);
  });
}
