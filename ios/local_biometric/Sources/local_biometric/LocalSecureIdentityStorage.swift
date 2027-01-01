import Foundation
import LocalAuthentication
import Security

struct LocalBiometricConstants {
    static let servicePrefix = "com.amit.local_biometric"
    static let defaultAliasSuffix = "default"
    static let keyTagPrefix = "\(servicePrefix).key."

    private static func suffix(_ alias: String?) -> String { alias ?? defaultAliasSuffix }

    static func biometricKeyTag(_ alias: String?) -> Data {
        return (keyTagPrefix + suffix(alias)).data(using: .utf8)!
    }
    static func wrappedKeyService(_ alias: String?) -> String { "\(servicePrefix).wrapped.\(suffix(alias))" }
    static func domainStateService(_ alias: String?) -> String { "\(servicePrefix).domain.\(suffix(alias))" }
    static func metaService(_ alias: String?) -> String { "\(servicePrefix).meta.\(suffix(alias))" }
    static func rsaPublicKeyService(_ alias: String?) -> String { "\(servicePrefix).rsapub.\(suffix(alias))" }
}

// How an identity was created. Identities from 0.0.5 and earlier stored only `useCreds` (one
// byte), so every other field is nil for them: callers must treat nil as "unknown".
struct LocalIdentityMetadata {
    var useCreds: Bool
    var biometryCurrent: Bool?
    var requireAuthentication: Bool?
    var unlockedDeviceRequired: Bool?
    var rsaKeySize: Int?

    private static let version: UInt8 = 2

    // Layout v2: [useCreds, version, biometryCurrent, requireAuth, unlockedRequired, rsaHi, rsaLo].
    // Byte 0 stays `useCreds`, so a reader that only knows v1 still gets the right answer.
    func encoded() -> Data {
        let rsa = UInt16(clamping: rsaKeySize ?? 0)
        return Data([
            useCreds ? 1 : 0, Self.version,
            (biometryCurrent ?? false) ? 1 : 0,
            (requireAuthentication ?? true) ? 1 : 0,
            (unlockedDeviceRequired ?? false) ? 1 : 0,
            UInt8(rsa >> 8), UInt8(rsa & 0xFF),
        ])
    }

    static func decode(_ d: Data) -> LocalIdentityMetadata? {
        let b = [UInt8](d)
        guard let first = b.first else { return nil }
        var meta = LocalIdentityMetadata(useCreds: first == 1)
        if b.count >= 7 && b[1] >= 2 {
            meta.biometryCurrent = b[2] == 1
            meta.requireAuthentication = b[3] == 1
            meta.unlockedDeviceRequired = b[4] == 1
            let rsa = Int(b[5]) << 8 | Int(b[6])
            meta.rsaKeySize = rsa == 0 ? nil : rsa
        }
        return meta
    }
}

class LocalSecureIdentityStorage {

    // Keychain accessibility for the plugin's own records of an identity (wrapped RSA key, RSA
    // public key, metadata, domain state). Always ThisDeviceOnly: none of them is any use on
    // another device, since the Secure Enclave key they belong to can't leave this one.
    // An identity that needs authentication also needs a passcode (the Secure Enclave key is
    // WhenPasscodeSet). One created with `requireAuthentication: false` must not: earlier
    // versions stored its wrapped RSA key as WhenPasscodeSet anyway, so on a device without a
    // passcode the save failed silently and the identity signed as EC while reporting RSA.
    static func recordAccessibility(requireAuthentication: Bool, unlockedDeviceRequired: Bool) -> CFString {
        if requireAuthentication { return kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly }
        return unlockedDeviceRequired ? kSecAttrAccessibleWhenUnlockedThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }

    // `requireAuthentication: false` -- security-model change, see the pigeon doc comment on
    // IdentityEnrollmentConfig.requireAuthentication -- drops `.userPresence`/`.biometryAny`/
    // `.biometryCurrentSet` from the access control entirely (only `.privateKeyUsage` remains,
    // meaning any use of the key is unrestricted by biometric/passcode gating) and switches from
    // `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` (requires a passcode to even be set) to
    // `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (device-bound, no passcode requirement),
    // or `WhenUnlockedThisDeviceOnly` with `unlockedDeviceRequired`.
    func createEcKey(alias: String?, meta: LocalIdentityMetadata) -> (SecKey?, String?) {
        let requireAuthentication = meta.requireAuthentication ?? true
        let flags: SecAccessControlCreateFlags
        if requireAuthentication {
            flags = [.privateKeyUsage, meta.useCreds ? .userPresence : ((meta.biometryCurrent ?? true) ? .biometryCurrentSet : .biometryAny)]
        } else {
            flags = [.privateKeyUsage]
        }
        let accessible = Self.recordAccessibility(requireAuthentication: requireAuthentication, unlockedDeviceRequired: meta.unlockedDeviceRequired ?? false)
        guard let access = SecAccessControlCreateWithFlags(kCFAllocatorDefault, accessible, flags, nil) else { return (nil, "SecAccessControlCreateWithFlags failed") }

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecAttrAccessControl as String: access,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: LocalBiometricConstants.biometricKeyTag(alias)
            ]
        ]

        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let code = error.map { String(CFErrorGetCode($0.takeRetainedValue())) }
            return (nil, code)
        }

        if requireAuthentication {
            // Always baseline the domain state, not just for `.biometryCurrentSet` keys: even a
            // `.biometryAny` key is invalidated by *removing all* enrolled biometrics (though not
            // by adding/changing one), so change detection needs a baseline for both invalidation
            // styles to tell "no change" from "haven't checked yet" in LocalIdentityChangeMonitor.
            // Skipped entirely when `requireAuthentication` is false: there is no biometric gating
            // to track domain-state changes for.
            saveDomainState(alias: alias)
        }
        guard saveMetadata(alias: alias, meta: meta) else {
            deleteIdentity(alias: alias)
            return (nil, "Could not save identity metadata")
        }
        return (key, nil)
    }

    // Baseline domain-state snapshot for `alias`, as captured by the most recent
    // saveDomainState call (at key creation, or re-baselined by acknowledgeIdentityChange).
    // Returns nil if no snapshot has ever been saved (e.g. the key predates this feature, or
    // biometrics were unavailable at enrollment time).
    func getDomainState(alias: String?) -> Data? {
        readData(service: LocalBiometricConstants.domainStateService(alias))
    }

    @discardableResult
    func saveWrappedRsa(alias: String?, wrapped: Data, accessible: CFString) -> Bool {
        writeData(service: LocalBiometricConstants.wrappedKeyService(alias), data: wrapped, accessible: accessible)
    }

    func getWrappedRsa(alias: String?) -> Data? {
        readData(service: LocalBiometricConstants.wrappedKeyService(alias))
    }

    // The wrapped RSA private key blob (saveWrappedRsa/getWrappedRsa above) can only be read back
    // by decrypting it with the Secure Enclave EC key, which requires a biometric prompt --
    // that's unsuitable for a cheap `getIdentityStatus` lookup. The RSA *public* key isn't
    // secret, so it's persisted separately here (in DER SubjectPublicKeyInfo form) at enrollment
    // time so status queries can read it back without ever touching the EC key.
    @discardableResult
    func saveRsaPublicKeySpki(alias: String?, spki: Data, accessible: CFString) -> Bool {
        writeData(service: LocalBiometricConstants.rsaPublicKeyService(alias), data: spki, accessible: accessible)
    }

    func getRsaPublicKeySpki(alias: String?) -> Data? {
        readData(service: LocalBiometricConstants.rsaPublicKeyService(alias))
    }

    func getEcKey(alias: String?, context: LAContext?) -> (SecKey?, OSStatus) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: LocalBiometricConstants.biometricKeyTag(alias),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true
        ]
        if let context = context {
            query[kSecUseAuthenticationContext as String] = context
        }

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let result = result {
            return ((result as! SecKey), status)
        }
        return (nil, status)
    }

    func deleteIdentity(alias: String?) {
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: LocalBiometricConstants.biometricKeyTag(alias)
        ] as CFDictionary)
        for service in [
            LocalBiometricConstants.wrappedKeyService(alias),
            LocalBiometricConstants.domainStateService(alias),
            LocalBiometricConstants.metaService(alias),
            LocalBiometricConstants.rsaPublicKeyService(alias),
        ] {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        }
    }

    // Deletes only what this plugin created. Earlier versions deleted *every* key and generic
    // password in the app's Keychain -- including other libraries' data -- because the
    // queries had no tag or service filter.
    // Returns false if anything of ours is left.
    func deleteAllIdentities() -> Bool {
        for tag in ourKeyTags() {
            SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag] as CFDictionary)
        }
        for service in ourServices() {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        }
        return ourKeyTags().isEmpty && ourServices().isEmpty
    }

    // The default identity's tag ends in "default", so it's reported as nil.
    func listAliases() -> [String?] {
        let aliases: [String?] = ourKeyTags().compactMap { tag in
            guard let s = String(data: tag, encoding: .utf8), s.hasPrefix(LocalBiometricConstants.keyTagPrefix) else { return nil }
            let suffix = String(s.dropFirst(LocalBiometricConstants.keyTagPrefix.count))
            return suffix == LocalBiometricConstants.defaultAliasSuffix ? .some(nil) : .some(suffix)
        }
        return aliases.sorted { ($0 ?? "") < ($1 ?? "") }
    }

    // Attribute-only queries (no kSecReturnData/kSecReturnRef) never need the user, so they work
    // even when the Keychain holds items behind Face ID -- ours or another library's.
    private func attributeQuery(_ itemClass: CFString) -> [[String: Any]] {
        let query: [String: Any] = [
            kSecClass as String: itemClass,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return [] }
        return result as? [[String: Any]] ?? []
    }

    private func ourKeyTags() -> [Data] {
        let prefix = LocalBiometricConstants.keyTagPrefix.data(using: .utf8)!
        return attributeQuery(kSecClassKey).compactMap { $0[kSecAttrApplicationTag as String] as? Data }
            .filter { $0.starts(with: prefix) }
    }

    private func ourServices() -> [String] {
        let prefix = LocalBiometricConstants.servicePrefix + "."
        return Array(Set(attributeQuery(kSecClassGenericPassword).compactMap { $0[kSecAttrService as String] as? String }
            .filter { $0.hasPrefix(prefix) }))
    }

    func saveDomainState(alias: String?) {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        guard let state = ctx.evaluatedPolicyDomainState else { return }
        writeData(service: LocalBiometricConstants.domainStateService(alias), data: state, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    }

    @discardableResult
    private func saveMetadata(alias: String?, meta: LocalIdentityMetadata) -> Bool {
        writeData(service: LocalBiometricConstants.metaService(alias), data: meta.encoded(), accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    }

    func getMetadata(alias: String?) -> LocalIdentityMetadata? {
        readData(service: LocalBiometricConstants.metaService(alias)).flatMap(LocalIdentityMetadata.decode)
    }

    // --- Generic password helpers ---

    @discardableResult
    private func writeData(service: String, data: Data, accessible: CFString) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: service,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = accessible
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    private func readData(service: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: service,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess {
            return result as? Data
        }
        return nil
    }
}
