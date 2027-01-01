#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import LocalAuthentication

public class LocalBiometricPlugin: NSObject, FlutterPlugin, LocalBiometricApi {

    private let storage = LocalSecureIdentityStorage()
    private let crypto = LocalIdentityCryptoEngine()
    private let changeMonitor = LocalIdentityChangeMonitor()
    private let retryWaiter = LocalPendingAuthRetryWaiter()
    private static let maxBackgroundRetries = 3

    // Tracks whichever LAContext is currently presenting a prompt, so stopAuthentication() can
    // cancel it. Cleared once the operation that created it completes, so a later
    // stopAuthentication() call can't invalidate an unrelated, already-finished context.
    private var currentContext: LAContext?
    // The context stopAuthentication() invalidated last. LocalAuthentication reports that as
    // appCancel, the same code as a system interruption, which persistAcrossBackgrounding would
    // retry. An explicit stop is the caller's cancel, so it's reported as userCanceled, as on
    // Android (see LocalBiometricAuthenticator.stopAuthentication).
    private weak var stoppedContext: LAContext?

    private func wasStopped(_ ctx: LAContext) -> Bool { stoppedContext === ctx }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = LocalBiometricPlugin()
        #if os(iOS)
        let messenger = registrar.messenger()
        #elseif os(macOS)
        let messenger = registrar.messenger
        #endif
        LocalBiometricApiSetup.setUp(binaryMessenger: messenger, api: instance)

        let eventChannel = FlutterEventChannel(name: "com.amit.local_biometric/changes", binaryMessenger: messenger)
        eventChannel.setStreamHandler(instance.changeMonitor)
    }

    // Bridges LAContext's completion-handler-based evaluatePolicy into Swift's
    // async/await world (LocalAuthentication itself is not async-throws on the
    // iOS 16/macOS 13 SDKs this plugin targets, so every prompt-issuing method
    // below funnels through this).
    private func evaluatePolicy(_ ctx: LAContext, policy: LAPolicy, reason: String) async -> (success: Bool, error: Error?) {
        await withCheckedContinuation { continuation in
            ctx.evaluatePolicy(policy, localizedReason: reason) { success, error in
                continuation.resume(returning: (success, error))
            }
        }
    }

    private func trackContext<T>(_ ctx: LAContext, _ body: () async -> T) async -> T {
        currentContext = ctx
        defer { if currentContext === ctx { currentContext = nil } }
        return await body()
    }

    // Backs `persistAcrossBackgrounding`. `block` is the entire operation (prompt + crypto), run
    // fresh on every attempt -- never resumed mid-flight. Bounded so a device stuck rapidly
    // backgrounding/foregrounding can't spin forever.
    private func withBackgroundRetry<T>(persist: Bool?, isSystemCanceled: (T) -> Bool, block: () async -> T) async -> T {
        var result = await block()
        guard persist == true else { return result }
        var attempts = 0
        while isSystemCanceled(result) && attempts < Self.maxBackgroundRetries {
            attempts += 1
            await retryWaiter.awaitResume()
            result = await block()
        }
        return result
    }

    // --- API Implementation ---
    //
    // Every method here is `async throws`, matching Pigeon 28's default async-throws Swift
    // codegen (see LocalBiometricApi.swift's generated `protocol LocalBiometricApi`). As with
    // the previous callback-based code, recoverable failures (wrong biometric, lockout, missing
    // key, etc.) are reported *in-band* via the `code`/`error` fields on the returned result
    // object -- none of these methods actually throw a Swift error, matching the old code's
    // exclusive use of `completion(.success(...))` (never `.failure`). This migration is a
    // calling-convention change only, not a behavior change.

    func checkAvailability() async throws -> IdentityAvailability {
        let ctx = LAContext()
        var error: NSError?
        let available = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)

        var types: [IdentityBiometricType?] = []
        // -7 or -8 can indicate lockout depending on iOS version/context
        let isLockedOut = error?.code == LAError.biometryLockout.rawValue || error?.code == -7 || error?.code == -8

        if available || isLockedOut {
            if #available(iOS 11.0, *) {
                switch ctx.biometryType {
                case .faceID: types.append(.face)
                case .touchID: types.append(.fingerprint)
                default: break
                }
            }
        }

        print("[LocalBiometric] checkAvailability: available=\(available), error=\(String(describing: error)), isLockedOut=\(isLockedOut)")

        // Face ID and Touch ID are both strong biometrics, so strong == weak == available and
        // there is no "weak only" case on iOS/macOS.
        return IdentityAvailability(
            canAuthenticate: available,
            hasEnrolledBiometrics: error?.code != LAError.biometryNotEnrolled.rawValue,
            availableBiometrics: types,
            reason: isLockedOut ? "lockedOutPermanent" : error?.localizedDescription,
            hasStrongBiometric: available,
            hasWeakBiometric: available,
            weakOnly: false
        )
    }

    func enrollIdentity(keyAlias: String?, config: IdentityEnrollmentConfig?, keyFormat: IdentityKeyFormat, promptMessage: String?) async throws -> IdentityEnrollmentResult {
        return await withBackgroundRetry(persist: config?.persistAcrossBackgrounding, isSystemCanceled: { $0.code == .systemCanceled }) {
            await self.enrollIdentityAttempt(keyAlias: keyAlias, config: config, keyFormat: keyFormat, promptMessage: promptMessage)
        }
    }

    private static let supportedRsaSizes: [Int] = [2048, 3072]
    // The Secure Enclave only has P-256.
    private static let supportedEcSizes: [Int] = [256]

    private func enrollIdentityAttempt(keyAlias: String?, config: IdentityEnrollmentConfig?, keyFormat: IdentityKeyFormat, promptMessage: String?) async -> IdentityEnrollmentResult {
        let sigType = config?.signatureType ?? .rsa
        let useCreds = config?.useDeviceCredentials ?? false
        let requireAuth = config?.requireAuthentication ?? true
        // Defaults to true like on Android and in the docs. Earlier versions defaulted to false
        // on iOS/macOS only, so an unset option created a `.biometryAny` key that survived a new
        // fingerprint or face.
        let biometryCurrent = config?.setInvalidatedByBiometricEnrollment ?? true
        let supported = sigType == .rsa ? Self.supportedRsaSizes : Self.supportedEcSizes
        let keySize = config?.keySize.map(Int.init) ?? supported[0]

        if config?.failIfExists == true {
            let (existing, _) = storage.getEcKey(alias: keyAlias, context: nil)
            if existing != nil {
                return IdentityEnrollmentResult(publicKey: nil, error: "Identity exists", code: .keyAlreadyExists)
            }
        }

        // Everything that can fail is checked, and the enforceBiometric prompt shown, before the
        // existing identity is deleted. Earlier versions deleted it first, so a canceled prompt
        // or a device without a passcode left the alias with no key at all.
        guard supported.contains(keySize) else {
            return IdentityEnrollmentResult(error: "\(sigType == .rsa ? "RSA" : "ECDSA") key size \(keySize) is not supported (supported: \(supported))", code: .notSupported)
        }
        if config?.requireHardwareBacked == true && sigType == .rsa {
            return IdentityEnrollmentResult(error: "RSA identities are software keys wrapped by the Secure Enclave; use ECDSA for a hardware-backed key", code: .notSupported)
        }
        if requireAuth {
            let ctx = LAContext()
            var error: NSError?
            if !ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
                let code = error?.code ?? 0
                return IdentityEnrollmentResult(error: error?.localizedDescription, code: code == LAError.passcodeNotSet.rawValue ? .passcodeNotSet : .notAvailable, nativeErrorCode: String(code))
            }
            // A biometric-only key (and its domain-state baseline) needs usable biometrics now.
            if !useCreds {
                var bioError: NSError?
                if !ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioError) {
                    let code = bioError?.code ?? 0
                    return IdentityEnrollmentResult(error: bioError?.localizedDescription, code: mapLAErrorCode(code, lockout: .lockedOut), nativeErrorCode: String(code))
                }
            }
        }

        var authType: IdentityAuthType? = nil
        if config?.enforceBiometric == true {
            let ctx = makeContext(reason: promptMessage, defaultReason: "Enroll", allowCreds: useCreds, cancelTitle: config?.cancelButtonText, fallbackTitle: config?.fallbackButtonText)
            let (success, error) = await trackContext(ctx) {
                await self.evaluatePolicy(ctx, policy: useCreds ? .deviceOwnerAuthentication : .deviceOwnerAuthenticationWithBiometrics, reason: ctx.localizedReason)
            }
            if !success {
                let laCode = (error as NSError?)?.code ?? 0
                let code = wasStopped(ctx) ? .userCanceled : mapLAErrorCode(laCode, lockout: .lockedOut)
                return IdentityEnrollmentResult(error: error?.localizedDescription, code: code, nativeErrorCode: String(laCode))
            }
            authType = useCreds ? .unknown : .biometric
        }

        storage.deleteIdentity(alias: keyAlias)
        let meta = LocalIdentityMetadata(
            useCreds: useCreds, biometryCurrent: biometryCurrent, requireAuthentication: requireAuth,
            unlockedDeviceRequired: config?.unlockedDeviceRequired ?? false,
            rsaKeySize: sigType == .rsa ? keySize : nil
        )
        let (ecKeyResult, ecError) = storage.createEcKey(alias: keyAlias, meta: meta)
        guard let ecKey = ecKeyResult else {
            return IdentityEnrollmentResult(error: "Secure Enclave key creation failed", code: .notAvailable, nativeErrorCode: ecError)
        }

        if sigType == .ecdsa {
            return IdentityEnrollmentResult(
                publicKey: crypto.formatKey(SecKeyCopyPublicKey(ecKey)!, format: keyFormat),
                publicKeyBytes: SecKeyCopyPublicKey(ecKey).flatMap { crypto.subjectPublicKeyInfoData(for: $0) }.map { FlutterStandardTypedData(bytes: $0) },
                code: .success, algorithm: "EC", keySize: 256, isHybridMode: false, authenticationType: authType,
                securityLevel: .secureEnclave
            )
        }

        let rsaAttrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: keySize, kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]]
        var error: Unmanaged<CFError>?
        let accessible = LocalSecureIdentityStorage.recordAccessibility(requireAuthentication: requireAuth, unlockedDeviceRequired: meta.unlockedDeviceRequired ?? false)
        guard let rsaPriv = SecKeyCreateRandomKey(rsaAttrs as CFDictionary, &error),
              let rsaData = SecKeyCopyExternalRepresentation(rsaPriv, &error) as Data?,
              let pub = SecKeyCopyPublicKey(ecKey),
              let wrapped = SecKeyCreateEncryptedData(pub, .eciesEncryptionStandardX963SHA256AESGCM, rsaData as CFData, &error) as Data?,
              let rsaPub = SecKeyCopyPublicKey(rsaPriv),
              let spki = crypto.subjectPublicKeyInfoData(for: rsaPub) else {
            let (code, native) = cfFailure(error)
            storage.deleteIdentity(alias: keyAlias)
            return IdentityEnrollmentResult(error: "RSA key creation failed", code: code, nativeErrorCode: native)
        }
        // Persist the RSA public key's SPKI bytes so getIdentityStatus can report it later without
        // unwrapping the private key (which would need a biometric prompt). Both saves are checked:
        // an identity without its wrapped RSA key would sign with the EC key while reporting RSA.
        guard storage.saveWrappedRsa(alias: keyAlias, wrapped: wrapped, accessible: accessible),
              storage.saveRsaPublicKeySpki(alias: keyAlias, spki: spki, accessible: accessible) else {
            storage.deleteIdentity(alias: keyAlias)
            return IdentityEnrollmentResult(error: "Could not save the wrapped RSA key to the Keychain", code: .notAvailable)
        }
        return IdentityEnrollmentResult(
            publicKey: crypto.formatKeyData(spki, format: keyFormat),
            publicKeyBytes: FlutterStandardTypedData(bytes: spki),
            code: .success, algorithm: "RSA", keySize: Int64(keySize), isHybridMode: true, authenticationType: authType,
            securityLevel: .software
        )
    }

    // LAContext for a prompt. A blank reason falls back to a default: LAContext raises an
    // exception for an empty localizedReason. The fallback button shows `fallbackTitle` when the
    // device credential isn't allowed, and is hidden when there's no such title.
    private func makeContext(reason: String?, defaultReason: String, allowCreds: Bool?, cancelTitle: String?, fallbackTitle: String?) -> LAContext {
        let ctx = LAContext()
        ctx.localizedReason = Self.nonBlank(reason) ?? defaultReason
        if let cancel = Self.nonBlank(cancelTitle) {
            ctx.localizedCancelTitle = cancel
        }
        if allowCreds != true {
            if let fallback = Self.nonBlank(fallbackTitle) {
                ctx.localizedFallbackTitle = fallback
            } else if allowCreds == false {
                ctx.localizedFallbackTitle = ""
            }
        }
        return ctx
    }

    private static func nonBlank(_ s: String?) -> String? {
        guard let s = s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }

    // LAError codes from a prompt LAContext showed itself (enrollment, presence checks).
    private func mapLAErrorCode(_ code: Int, lockout: IdentityError) -> IdentityError {
        switch code {
        case LAError.userCancel.rawValue: return .userCanceled
        case LAError.userFallback.rawValue: return .userFallback
        case LAError.biometryLockout.rawValue, -7, -8: return lockout
        case LAError.biometryNotAvailable.rawValue: return .notAvailable
        case LAError.biometryNotEnrolled.rawValue: return .notEnrolled
        case LAError.passcodeNotSet.rawValue: return .passcodeNotSet
        case LAError.authenticationFailed.rawValue: return .authenticationFailed
        case LAError.notInteractive.rawValue: return .notInteractive
        // The prompt was interrupted by the system (e.g. the app was backgrounded mid-prompt),
        // which is exactly what `persistAcrossBackgrounding` needs to detect to know when to retry.
        case LAError.systemCancel.rawValue, LAError.appCancel.rawValue: return .systemCanceled
        case LAError.invalidContext.rawValue: return .userCanceled
        default: return .unknown
        }
    }

    func signPayload(payload: String, keyAlias: String?, config: IdentitySignatureConfig?, signatureFormat: IdentitySignatureFormat, keyFormat: IdentityKeyFormat, promptMessage: String?) async throws -> IdentitySignatureResult {
        await withBackgroundRetry(persist: config?.persistAcrossBackgrounding, isSystemCanceled: { $0.code == .systemCanceled }) {
            self.signInternal(data: Data(payload.utf8), alias: keyAlias, config: config, sigFormat: signatureFormat, keyFormat: keyFormat, prompt: promptMessage)
        }
    }

    func signPayloadBytes(payload: FlutterStandardTypedData, keyAlias: String?, config: IdentitySignatureConfig?, signatureFormat: IdentitySignatureFormat, keyFormat: IdentityKeyFormat, promptMessage: String?) async throws -> IdentitySignatureResult {
        await withBackgroundRetry(persist: config?.persistAcrossBackgrounding, isSystemCanceled: { $0.code == .systemCanceled }) {
            self.signInternal(data: payload.data, alias: keyAlias, config: config, sigFormat: signatureFormat, keyFormat: keyFormat, prompt: promptMessage)
        }
    }

    private func rsaKeySize(alias: String?) -> Int {
        storage.getMetadata(alias: alias)?.rsaKeySize ?? 2048
    }

    // Synchronous: Security framework's biometric-gated Keychain lookups
    // (storage.getEcKey/SecKeyCreateSignature) block internally while
    // presenting the system biometric UI, so no continuation bridging is
    // needed here (matches the previous callback-based code, which also
    // called these APIs directly rather than wrapping them).
    private func signInternal(data: Data, alias: String?, config: IdentitySignatureConfig?, sigFormat: IdentitySignatureFormat, keyFormat: IdentityKeyFormat, prompt: String?) -> IdentitySignatureResult {
        let ctx = makeContext(reason: prompt, defaultReason: "Sign", allowCreds: config?.allowDeviceCredentials, cancelTitle: config?.cancelButtonText, fallbackTitle: config?.fallbackButtonText)
        currentContext = ctx
        defer { if currentContext === ctx { currentContext = nil } }
        var result = signCore(ctx: ctx, data: data, alias: alias, sigFormat: sigFormat, keyFormat: keyFormat)
        if result.code != .success && wasStopped(ctx) { result.code = .userCanceled }
        return result
    }

    private func signCore(ctx: LAContext, data: Data, alias: String?, sigFormat: IdentitySignatureFormat, keyFormat: IdentityKeyFormat) -> IdentitySignatureResult {

        let (ecKeyResult, status) = storage.getEcKey(alias: alias, context: ctx)

        if let ecKey = ecKeyResult {
            var error: Unmanaged<CFError>?
            if let wrapped = storage.getWrappedRsa(alias: alias) {
                let size = rsaKeySize(alias: alias)
                guard let rsaData = SecKeyCreateDecryptedData(ecKey, .eciesEncryptionStandardX963SHA256AESGCM, wrapped as CFData, &error) as Data? else {
                    let (errorCode, nativeCode) = cfFailure(error)
                    print("[LocalBiometric] Decrypt FAIL: \(errorCode)")
                    return IdentitySignatureResult(code: errorCode, nativeErrorCode: nativeCode)
                }
                guard let rsaPriv = SecKeyCreateWithData(rsaData as CFData, [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits as String: size] as CFDictionary, nil),
                      let sig = SecKeyCreateSignature(rsaPriv, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, &error) as Data? else {
                    let (errorCode, nativeCode) = cfFailure(error)
                    print("[LocalBiometric] RSA Sign FAIL: \(errorCode)")
                    return IdentitySignatureResult(code: errorCode, nativeErrorCode: nativeCode)
                }
                let pubStr = storage.getRsaPublicKeySpki(alias: alias).map { crypto.formatKeyData($0, format: keyFormat) }
                return IdentitySignatureResult(signature: crypto.formatSignature(sig, format: sigFormat), signatureBytes: FlutterStandardTypedData(bytes: sig), publicKey: pubStr, code: .success, algorithm: "RSA", keySize: Int64(size))
            } else {
                guard let sig = SecKeyCreateSignature(ecKey, .ecdsaSignatureMessageX962SHA256, data as CFData, &error) as Data? else {
                    let (errorCode, nativeCode) = cfFailure(error)
                    print("[LocalBiometric] EC Sign FAIL: \(errorCode)")
                    return IdentitySignatureResult(code: errorCode, nativeErrorCode: nativeCode)
                }
                let pubStr = SecKeyCopyPublicKey(ecKey).map { crypto.formatKey($0, format: keyFormat) }
                return IdentitySignatureResult(signature: crypto.formatSignature(sig, format: sigFormat), signatureBytes: FlutterStandardTypedData(bytes: sig), publicKey: pubStr, code: .success, algorithm: "EC", keySize: 256)
            }
        } else {
            let errorCode = mapKeyLookupFailure(status: status, ctx: ctx)
            print("[LocalBiometric] sign FAIL: status=\(status), mapped=\(errorCode)")
            return IdentitySignatureResult(code: errorCode, nativeErrorCode: String(status))
        }
    }

    // Shared by signInternal and decryptPayload: both look up the identity's EC key via
    // storage.getEcKey(alias:context:) first, and need the same error classification when that
    // lookup fails (key never enrolled vs. locked out vs. user canceled the prompt LAContext
    // presented while attempting the lookup).
    private func mapKeyLookupFailure(status: OSStatus, ctx: LAContext) -> IdentityError {
        // LAError codes:
        // -7 is biometryLockout
        // -6 is biometryNotAvailable
        // -8 is biometryNotEnrolled

        var laError: NSError?
        let canAuth = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &laError)
        let laCode = laError?.code ?? 0

        if status == errSecItemNotFound {
            return .keyNotFound
        } else if laCode == -7 || laCode == -8 || laCode == LAError.biometryLockout.rawValue {
            return .lockedOutPermanent
        } else if status == errSecUserCanceled || laCode == LAError.userCancel.rawValue {
            return .userCanceled
        } else if laCode == LAError.authenticationFailed.rawValue {
            return .authenticationFailed
        } else if laCode == LAError.notInteractive.rawValue {
            return .notInteractive
        } else if status == errSecInteractionNotAllowed || laCode == LAError.systemCancel.rawValue || laCode == LAError.appCancel.rawValue {
            // errSecInteractionNotAllowed is the best available signal that the app couldn't
            // present the Keychain's biometric UI at all (e.g. backgrounded) -- unverified against
            // real-device behavior for this specific SecItemCopyMatching path, unlike the -7/-8
            // lockout codes above which were empirically confirmed (see file-level comments).
            return .systemCanceled
        } else if status == errSecAuthFailed {
            // Sometimes Secure Enclave returns authFailed instead of specific lockout error
            // so we re-check policy to confirm lockout
            if !canAuth && (laCode == -7 || laCode == -8 || laCode == LAError.biometryLockout.rawValue) {
                return .lockedOutPermanent
            }
        }
        return .unknown
    }

    // Errors from the Secure Enclave operation itself (SecKeyCreateSignature /
    // SecKeyCreateDecryptedData), where the Keychain showed the prompt. Their codes are LAError
    // codes when authentication failed. -3 (userFallback) is mapped best-effort: it's what
    // LocalAuthentication uses for the fallback button, not verified on a device for this path.
    private func mapCFError(_ error: CFError?) -> IdentityError {
        guard let error = error else { return .unknown }
        let code = CFErrorGetCode(error)
        let domain = CFErrorGetDomain(error) as String

        print("[LocalBiometric] CFError: domain=\(domain), code=\(code)")

        if code == -7 || code == -8 || code == LAError.biometryLockout.rawValue {
            return .lockedOut
        }
        if code == LAError.userCancel.rawValue || code == -2 || code == Int(errSecUserCanceled) {
            return .userCanceled
        }
        if code == LAError.userFallback.rawValue {
            return .userFallback
        }
        if code == LAError.authenticationFailed.rawValue {
            return .authenticationFailed
        }
        if code == LAError.systemCancel.rawValue || code == LAError.appCancel.rawValue {
            return .systemCanceled
        }
        return .unknown
    }

    // Takes ownership of the CFError exactly once (calling takeRetainedValue() twice would
    // over-release it) and returns both the mapped IdentityError and the raw code for
    // nativeErrorCode.
    private func cfFailure(_ error: Unmanaged<CFError>?) -> (IdentityError, String?) {
        let cfError = error?.takeRetainedValue()
        return (mapCFError(cfError), cfError.map { String(CFErrorGetCode($0)) })
    }

    // RSA path: unwraps the ECIES-wrapped software RSA private key exactly like signInternal's
    // RSA path does, then decrypts with RSA-OAEP-SHA256 (SHA-256 for both the OAEP digest and
    // MGF1 -- unlike Android, whose Keystore uses MGF1-SHA-1; see doc/advanced.md).
    // EC path: decrypts directly against the Secure Enclave EC key via ECIES
    // (eciesEncryptionStandardX963SHA256AESGCM), the same algorithm already used to wrap/unwrap
    // the RSA blob -- this is iOS's native equivalent of Android's manual ECDH+AES-GCM hybrid
    // decrypt (LocalCryptographyProvider.kt's performHybridDecryption).
    func decryptPayload(payload: String, keyAlias: String?, payloadFormat: IdentityPayloadFormat, config: IdentityDecryptConfig?, promptMessage: String?) async throws -> IdentityDecryptResult {
        await withBackgroundRetry(persist: config?.persistAcrossBackgrounding, isSystemCanceled: { $0.code == .systemCanceled }) {
            guard let ciphertext = self.crypto.decodePayload(payload, format: payloadFormat) else {
                return IdentityDecryptResult(error: "Invalid payload", code: .invalidInput)
            }
            return self.decryptAttempt(ciphertext: ciphertext, keyAlias: keyAlias, config: config, promptMessage: promptMessage, asText: true)
        }
    }

    func decryptPayloadBytes(payload: FlutterStandardTypedData, keyAlias: String?, config: IdentityDecryptConfig?, promptMessage: String?) async throws -> IdentityDecryptResult {
        await withBackgroundRetry(persist: config?.persistAcrossBackgrounding, isSystemCanceled: { $0.code == .systemCanceled }) {
            self.decryptAttempt(ciphertext: payload.data, keyAlias: keyAlias, config: config, promptMessage: promptMessage, asText: false)
        }
    }

    private func decryptAttempt(ciphertext: Data, keyAlias: String?, config: IdentityDecryptConfig?, promptMessage: String?, asText: Bool) -> IdentityDecryptResult {
        guard !ciphertext.isEmpty else {
            return IdentityDecryptResult(error: "Empty payload", code: .invalidInput)
        }
        let ctx = makeContext(reason: promptMessage, defaultReason: "Decrypt", allowCreds: config?.allowDeviceCredentials, cancelTitle: config?.cancelButtonText, fallbackTitle: config?.fallbackButtonText)
        currentContext = ctx
        defer { if currentContext === ctx { currentContext = nil } }
        var result = decryptCore(ctx: ctx, ciphertext: ciphertext, keyAlias: keyAlias, asText: asText)
        if result.code != .success && result.code != .invalidInput && wasStopped(ctx) { result.code = .userCanceled }
        return result
    }

    private func decryptCore(ctx: LAContext, ciphertext: Data, keyAlias: String?, asText: Bool) -> IdentityDecryptResult {

        let (ecKeyResult, status) = storage.getEcKey(alias: keyAlias, context: ctx)
        guard let ecKey = ecKeyResult else {
            let errorCode = mapKeyLookupFailure(status: status, ctx: ctx)
            print("[LocalBiometric] decrypt FAIL (key lookup): status=\(status), mapped=\(errorCode)")
            return IdentityDecryptResult(code: errorCode, nativeErrorCode: String(status))
        }

        var error: Unmanaged<CFError>?
        let plaintext: Data
        if let wrapped = storage.getWrappedRsa(alias: keyAlias) {
            let size = rsaKeySize(alias: keyAlias)
            // Checked before the unwrap, which is what prompts.
            guard ciphertext.count == size / 8 else {
                return IdentityDecryptResult(error: "RSA ciphertext must be \(size / 8) bytes, got \(ciphertext.count)", code: .invalidInput)
            }
            guard let rsaData = SecKeyCreateDecryptedData(ecKey, .eciesEncryptionStandardX963SHA256AESGCM, wrapped as CFData, &error) as Data? else {
                let (errorCode, nativeCode) = cfFailure(error)
                print("[LocalBiometric] decrypt FAIL (RSA unwrap): \(errorCode)")
                return IdentityDecryptResult(code: errorCode, nativeErrorCode: nativeCode)
            }
            guard let rsaPriv = SecKeyCreateWithData(rsaData as CFData, [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits as String: size] as CFDictionary, nil) else {
                print("[LocalBiometric] decrypt FAIL: could not reconstruct unwrapped RSA key")
                return IdentityDecryptResult(error: "RSA key unwrap failed", code: .unknown)
            }
            guard let decrypted = SecKeyCreateDecryptedData(rsaPriv, .rsaEncryptionOAEPSHA256, ciphertext as CFData, &error) as Data? else {
                let (errorCode, nativeCode) = cfFailure(error)
                print("[LocalBiometric] decrypt FAIL (RSA-OAEP): \(errorCode)")
                // A ciphertext that doesn't decrypt under this key is bad input, not an unknown error.
                return IdentityDecryptResult(error: "Decryption failed", code: errorCode == .unknown ? .invalidInput : errorCode, nativeErrorCode: nativeCode)
            }
            plaintext = decrypted
        } else {
            guard ciphertext.count > 65 + 16, ciphertext.first == 0x04 else {
                return IdentityDecryptResult(error: "Payload is too short to be an ECIES ciphertext", code: .invalidInput)
            }
            guard let decrypted = SecKeyCreateDecryptedData(ecKey, .eciesEncryptionStandardX963SHA256AESGCM, ciphertext as CFData, &error) as Data? else {
                let (errorCode, nativeCode) = cfFailure(error)
                print("[LocalBiometric] decrypt FAIL (ECIES): \(errorCode)")
                return IdentityDecryptResult(code: errorCode, nativeErrorCode: nativeCode)
            }
            plaintext = decrypted
        }

        let bytes = FlutterStandardTypedData(bytes: plaintext)
        guard asText else {
            return IdentityDecryptResult(decryptedBytes: bytes, code: .success)
        }
        // Matches Android's convention (`String(decrypted)`): the plaintext bytes are
        // interpreted directly as a UTF-8 string, not base64-encoded. decryptPayloadBytes is the
        // call for binary plaintext.
        guard let plaintextString = String(data: plaintext, encoding: .utf8) else {
            return IdentityDecryptResult(decryptedBytes: bytes, error: "Decrypted data is not valid UTF-8; use decryptPayloadBytes", code: .invalidInput)
        }
        return IdentityDecryptResult(decryptedData: plaintextString, decryptedBytes: bytes, code: .success)
    }

    func revokeIdentity(keyAlias: String?) async throws -> Bool {
        storage.deleteIdentity(alias: keyAlias)
        return storage.getEcKey(alias: keyAlias, context: nil).0 == nil
    }

    func revokeAllIdentities() async throws -> Bool {
        storage.deleteAllIdentities()
    }

    func listIdentityAliases() async throws -> [String?] {
        storage.listAliases()
    }

    func supportedKeySizes(type: IdentitySignatureType) async throws -> [Int64] {
        (type == .rsa ? Self.supportedRsaSizes : Self.supportedEcSizes).map(Int64.init)
    }

    // Deliberately promptless: getEcKey(context: nil) only obtains a SecKey *reference* (a local
    // operation), and reading a public key from a reference or from previously-persisted SPKI
    // bytes never touches the Secure Enclave's access control -- only an actual sign/decrypt
    // operation does. checkValidity's domain-state comparison is similarly promptless (it only
    // needs `canEvaluatePolicy`, not `evaluatePolicy`). This intentionally mirrors Android's
    // getIdentityStatus, which also never shows a biometric prompt.
    func getIdentityStatus(keyAlias: String?, checkValidity: Bool, keyFormat: IdentityKeyFormat) async throws -> IdentityInfo {
        let (key, status) = storage.getEcKey(alias: keyAlias, context: nil)
        guard let ecKey = key else {
            if status != errSecItemNotFound {
                // A Keychain that can't be read isn't "no identity": an app treating it as one
                // would re-enroll and replace the real key. Retry before concluding.
                throw PigeonError(code: "notAvailable", message: "Keychain unavailable (OSStatus \(status))", details: nil)
            }
            return IdentityInfo(exists: false)
        }

        // isHybridMode/publicKey follow iOS's convention (the opposite of Android's):
        // a wrapped RSA blob present means this identity's primary key is RSA (isHybridMode
        // true), not that the EC key has a *separate* decrypt capability the way Android's
        // HYBRID_EC mode does -- so decryptingPublicKey/decryptingAlgorithm/decryptingKeySize
        // have no iOS equivalent and stay nil.
        let meta = storage.getMetadata(alias: keyAlias)
        let hasWrappedRsa = storage.getWrappedRsa(alias: keyAlias) != nil
        let algorithm = hasWrappedRsa ? "RSA" : "EC"
        let keySize: Int64 = hasWrappedRsa ? Int64(meta?.rsaKeySize ?? 2048) : 256
        let publicKeyStr: String?
        if hasWrappedRsa {
            publicKeyStr = storage.getRsaPublicKeySpki(alias: keyAlias).map { crypto.formatKeyData($0, format: keyFormat) }
        } else {
            publicKeyStr = SecKeyCopyPublicKey(ecKey).map { crypto.formatKey($0, format: keyFormat) }
        }

        let requiresAuth = meta?.requireAuthentication
        var isValid = true
        if checkValidity && requiresAuth != false && meta?.useCreds != true {
            let ctx = LAContext()
            var error: NSError?
            let canAuth = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
            if meta?.biometryCurrent == false {
                // A `.biometryAny` key survives a new fingerprint or face; only removing every
                // enrolled biometric invalidates it.
                isValid = error?.code != LAError.biometryNotEnrolled.rawValue
            } else if canAuth, let baseline = storage.getDomainState(alias: keyAlias), let current = ctx.evaluatedPolicyDomainState {
                // `.biometryCurrentSet` (or unknown, for identities from 0.0.5 and earlier):
                // any change to the enrolled set invalidates the key.
                isValid = baseline == current
            }
            // If biometrics are currently unavailable, or no domain-state baseline was ever
            // recorded for this alias, validity can't be determined without a real crypto probe
            // (which would prompt the user just to answer a status query) -- default to `true`
            // rather than reporting a false negative.
        }

        return IdentityInfo(
            exists: true,
            isValid: isValid,
            algorithm: algorithm,
            keySize: keySize,
            isHybridMode: hasWrappedRsa,
            publicKey: publicKeyStr,
            securityLevel: hasWrappedRsa ? .software : .secureEnclave,
            requiresAuthentication: requiresAuth,
            invalidatedByBiometricEnrollment: requiresAuth == false ? false : (meta?.useCreds == true ? false : meta?.biometryCurrent),
            allowsDeviceCredentials: requiresAuth == false ? nil : meta?.useCreds
        )
    }

    // Note: `config?.sensitiveTransaction` is intentionally unused here -- it's an Android-only
    // flag (maps to BiometricPrompt.setConfirmationRequired, which has no LAContext/LAPolicy
    // equivalent), documented as ignored on iOS/macOS in the pigeon schema.
    func verifyPresence(promptMessage: String, config: PresencePromptConfig?) async throws -> PresencePromptResult {
        await withBackgroundRetry(persist: config?.persistAcrossBackgrounding, isSystemCanceled: { $0.code == .systemCanceled }) {
            await self.verifyPresenceAttempt(promptMessage: promptMessage, config: config)
        }
    }

    private func verifyPresenceAttempt(promptMessage: String, config: PresencePromptConfig?) async -> PresencePromptResult {
        let allowCredentials = config?.allowDeviceCredentials ?? false
        let ctx = makeContext(reason: promptMessage, defaultReason: "Authenticate", allowCreds: allowCredentials, cancelTitle: config?.cancelButtonText, fallbackTitle: config?.fallbackButtonText)
        let policy: LAPolicy = allowCredentials ? .deviceOwnerAuthentication : .deviceOwnerAuthenticationWithBiometrics

        let (success, error) = await trackContext(ctx) { await self.evaluatePolicy(ctx, policy: policy, reason: ctx.localizedReason) }
        if success {
            return PresencePromptResult(success: true, code: .success, authenticationType: allowCredentials ? .unknown : .biometric)
        }
        let nsError = error as NSError?
        let errorCode = wasStopped(ctx) ? .userCanceled : (nsError.map { mapLAErrorCode($0.code, lockout: .lockedOutPermanent) } ?? .unknown)
        return PresencePromptResult(success: false, error: nsError?.localizedDescription, code: errorCode, nativeErrorCode: nsError.map { String($0.code) })
    }

    func isDeviceSecure() async throws -> Bool {
        let ctx = LAContext()
        return ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    func acknowledgeIdentityChange() async throws {
        changeMonitor.acknowledgeChange()
    }

    func stopAuthentication() async throws -> Bool {
        guard let ctx = currentContext else { return false }
        currentContext = nil
        stoppedContext = ctx
        ctx.invalidate()
        return true
    }

    // No public API opens Face ID / Touch ID enrollment directly on iOS or macOS (only the app's
    // own Settings page), so report that nothing was opened.
    func openBiometricEnrollment(strength: IdentityBiometricStrength) async throws -> Bool {
        return false
    }
}
