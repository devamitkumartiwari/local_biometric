package com.amit.local_biometric

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import android.security.keystore.KeyProtection
import android.security.keystore.StrongBoxUnavailableException
import java.io.File
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.interfaces.ECPublicKey
import java.security.interfaces.RSAPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.RSAKeyGenParameterSpec
import java.util.UUID
import javax.crypto.spec.SecretKeySpec

enum class LocalKeyMode { RSA, EC_SIGN_ONLY, HYBRID_EC }

// Everything enrollIdentity needs to generate an identity key, resolved from
// IdentityEnrollmentConfig's nullable fields (defaults applied by the caller).
data class LocalKeySpec(
    val type: IdentitySignatureType,
    val keySize: Int,
    val enableDecryption: Boolean,
    val useDeviceCredentials: Boolean,
    val invalidateOnEnrollment: Boolean,
    val requireAuthentication: Boolean,
    val unlockedDeviceRequired: Boolean,
    val attestationChallenge: ByteArray?
) {
    // StrongBox only has to support RSA-2048 and P-256 (plus AES/HMAC), so other sizes go
    // straight to the TEE instead of failing with StrongBoxUnavailableException.
    val strongBoxEligible: Boolean
        get() = (type == IdentitySignatureType.RSA && keySize == 2048) ||
            (type == IdentitySignatureType.ECDSA && keySize == 256)
}

class LocalBiometricManager(private val context: Context) {

    companion object {
        val SUPPORTED_RSA_SIZES = listOf(2048, 3072)
        val SUPPORTED_EC_SIZES = listOf(256, 384)

        fun curveName(keySize: Int) = if (keySize == 384) "secp384r1" else "secp256r1"
    }

    private fun keyStore(): KeyStore = KeyStore.getInstance(LocalBiometricConstants.KEYSTORE_PROVIDER).apply { load(null) }

    // --- Identity key generation ---

    fun generateIdentityKey(keyAlias: String?, spec: LocalKeySpec): KeyPair =
        generateUnder(LocalBiometricConstants.identityKeyAlias(keyAlias), spec, withAttestation = true)

    // requireHardwareBacked: Android can only tell where a key lives after generating it, and
    // generating under the real alias would already have replaced the old identity. So generate
    // a throwaway key with the same parameters under a probe alias, read where it landed, and
    // delete it. Costs one extra key generation, only when the option is set.
    fun isHardwareBacked(spec: LocalKeySpec): Boolean {
        val probeAlias = LocalBiometricConstants.PROBE_KEY_ALIAS_PREFIX + UUID.randomUUID()
        return try {
            val kp = generateUnder(probeAlias, spec, withAttestation = false)
            isSecureLevel(securityLevel(keyInfo(kp.private)))
        } finally {
            try { keyStore().deleteEntry(probeAlias) } catch (_: Exception) {}
        }
    }

    private fun generateUnder(androidAlias: String, spec: LocalKeySpec, withAttestation: Boolean): KeyPair {
        if (spec.strongBoxEligible && hasStrongBox()) {
            try {
                return buildAndGenerate(androidAlias, spec, withAttestation, strongBox = true)
            } catch (e: Exception) {
                // The feature flag says StrongBox exists but this key can't go there (busy chip,
                // unsupported parameter combination). Fall back to the TEE rather than failing.
                if (!isStrongBoxUnavailable(e)) throw e
            }
        }
        return buildAndGenerate(androidAlias, spec, withAttestation, strongBox = false)
    }

    private fun buildAndGenerate(androidAlias: String, spec: LocalKeySpec, withAttestation: Boolean, strongBox: Boolean): KeyPair {
        val isRsa = spec.type == IdentitySignatureType.RSA
        val purposes = if (isRsa && spec.enableDecryption) {
            KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_DECRYPT
        } else {
            KeyProperties.PURPOSE_SIGN
        }

        val builder = KeyGenParameterSpec.Builder(androidAlias, purposes)
            .setUserAuthenticationRequired(spec.requireAuthentication)

        if (isRsa) {
            builder.setDigests(KeyProperties.DIGEST_SHA256)
                .setSignaturePaddings(KeyProperties.SIGNATURE_PADDING_RSA_PKCS1)
                .setAlgorithmParameterSpec(RSAKeyGenParameterSpec(spec.keySize, RSAKeyGenParameterSpec.F4))
            if (spec.enableDecryption) builder.setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_RSA_OAEP)
        } else {
            // P-384 signs with SHA-384 (ES384). SHA-256 stays authorized too, so the identity
            // change monitor's initSign probe works the same way for every EC key.
            if (spec.keySize == 384) builder.setDigests(KeyProperties.DIGEST_SHA256, KeyProperties.DIGEST_SHA384)
            else builder.setDigests(KeyProperties.DIGEST_SHA256)
            builder.setAlgorithmParameterSpec(ECGenParameterSpec(curveName(spec.keySize)))
        }

        // setInvalidatedByBiometricEnrollment/setUserAuthenticationParameters are meaningless (and
        // some throw) on a key that doesn't require authentication at all.
        if (spec.requireAuthentication) {
            configureAuth(builder, spec.useDeviceCredentials, spec.invalidateOnEnrollment)
        }
        if (spec.unlockedDeviceRequired && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            builder.setUnlockedDeviceRequired(true)
        }
        if (withAttestation && spec.attestationChallenge != null) {
            builder.setAttestationChallenge(spec.attestationChallenge)
        }
        if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            builder.setIsStrongBoxBacked(true)
        }

        val algorithm = if (isRsa) KeyProperties.KEY_ALGORITHM_RSA else KeyProperties.KEY_ALGORITHM_EC
        val kpg = KeyPairGenerator.getInstance(algorithm, LocalBiometricConstants.KEYSTORE_PROVIDER)
        kpg.initialize(builder.build())
        return kpg.generateKeyPair()
    }

    // --- Hybrid EC master key ---

    // The AES key that wraps the hybrid decryption key is created in app memory (see
    // LocalCryptographyProvider.sealDecryptionKey) and imported here as decrypt-only. Generating it
    // inside the Keystore instead, as earlier versions did, needed a biometric prompt during
    // enrollment just to encrypt the wrapped key, after the old identity had already been replaced.
    fun importMasterKey(keyAlias: String?, aesKey: ByteArray, spec: LocalKeySpec) {
        val alias = LocalBiometricConstants.masterKeyAlias(keyAlias)
        fun protection(strongBox: Boolean): KeyProtection {
            val b = KeyProtection.Builder(KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setUserAuthenticationRequired(spec.requireAuthentication)
            if (spec.requireAuthentication) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    b.setUserAuthenticationParameters(0, authTypes(spec.useDeviceCredentials))
                } else {
                    @Suppress("DEPRECATION")
                    b.setUserAuthenticationValidityDurationSeconds(-1)
                }
                if (spec.invalidateOnEnrollment) b.setInvalidatedByBiometricEnrollment(true)
            }
            if (spec.unlockedDeviceRequired && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) b.setUnlockedDeviceRequired(true)
            // KeyProtection gained setIsStrongBoxBacked in API 31 (KeyGenParameterSpec had it in 28).
            if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) b.setIsStrongBoxBacked(true)
            return b.build()
        }

        val ks = keyStore()
        val entry = KeyStore.SecretKeyEntry(SecretKeySpec(aesKey, "AES"))
        if (hasStrongBox() && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                ks.setEntry(alias, entry, protection(strongBox = true))
                return
            } catch (e: Exception) {
                if (!isStrongBoxUnavailable(e)) throw e
            }
        }
        ks.setEntry(alias, entry, protection(strongBox = false))
    }

    // --- Files (hybrid mode) ---

    // New files go to noBackupFilesDir: the wrapped key is useless without its Keystore key, which
    // never leaves the device, so backing it up only restored orphaned files onto new phones.
    // Files written by earlier versions in filesDir are still read, and deleted with the identity.
    fun writeIdentityFile(name: String, bytes: ByteArray) {
        File(context.noBackupFilesDir, name).writeBytes(bytes)
        File(context.filesDir, name).let { if (it.exists()) wipe(it) }
    }

    fun readIdentityFile(name: String): ByteArray? {
        val file = identityFile(name) ?: return null
        return file.readBytes()
    }

    private fun identityFile(name: String): File? =
        listOf(File(context.noBackupFilesDir, name), File(context.filesDir, name)).firstOrNull { it.exists() }

    private fun wipe(file: File) {
        try { file.writeBytes(ByteArray(file.length().toInt())) } catch (_: Exception) {}
        file.delete()
    }

    // --- Deletion / lookup ---

    fun deleteIdentity(keyAlias: String?) {
        val ks = keyStore()
        ks.deleteEntry(LocalBiometricConstants.identityKeyAlias(keyAlias))
        ks.deleteEntry(LocalBiometricConstants.masterKeyAlias(keyAlias))

        listOf(LocalBiometricConstants.ecWrappedFilename(keyAlias), LocalBiometricConstants.ecPubFilename(keyAlias)).forEach { name ->
            listOf(context.noBackupFilesDir, context.filesDir).forEach { dir ->
                File(dir, name).let { if (it.exists()) wipe(it) }
            }
        }
    }

    // Returns true when nothing of this plugin's is left behind.
    fun deleteAllIdentities(): Boolean {
        val ks = keyStore()
        val prefixes = listOf(
            LocalBiometricConstants.KEY_ALIAS_PREFIX,
            LocalBiometricConstants.MASTER_KEY_ALIAS_PREFIX,
            LocalBiometricConstants.PROBE_KEY_ALIAS_PREFIX
        )
        fun ours(alias: String) = prefixes.any { alias.startsWith(it) }
        ks.aliases().toList().filter(::ours).forEach { ks.deleteEntry(it) }

        listOf(context.noBackupFilesDir, context.filesDir).forEach { dir ->
            dir.listFiles()?.forEach { file ->
                if (file.name.startsWith(LocalBiometricConstants.EC_WRAPPED_FILE_PREFIX) ||
                    file.name.startsWith(LocalBiometricConstants.EC_PUB_FILE_PREFIX)) {
                    wipe(file)
                }
            }
        }
        return keyStore().aliases().toList().none(::ours)
    }

    fun keyExists(keyAlias: String?): Boolean = keyStore().containsAlias(LocalBiometricConstants.identityKeyAlias(keyAlias))

    // The default identity's Keystore alias ends in "default", so it's reported as null.
    fun listAliases(): List<String?> =
        keyStore().aliases().toList()
            .filter { it.startsWith(LocalBiometricConstants.KEY_ALIAS_PREFIX) }
            .map { it.removePrefix(LocalBiometricConstants.KEY_ALIAS_PREFIX) }
            .map { if (it == LocalBiometricConstants.DEFAULT_ALIAS_SUFFIX) null else it }
            .sortedWith(nullsFirst(naturalOrder()))

    fun privateKeyEntry(keyAlias: String?): KeyStore.PrivateKeyEntry? =
        keyStore().getEntry(LocalBiometricConstants.identityKeyAlias(keyAlias), null) as? KeyStore.PrivateKeyEntry

    fun inferKeyMode(keyAlias: String?): LocalKeyMode? {
        val entry = privateKeyEntry(keyAlias) ?: return null
        return when (entry.certificate.publicKey) {
            is RSAPublicKey -> LocalKeyMode.RSA
            is ECPublicKey -> {
                if (identityFile(LocalBiometricConstants.ecWrappedFilename(keyAlias)) != null) LocalKeyMode.HYBRID_EC
                else LocalKeyMode.EC_SIGN_ONLY
            }
            else -> null
        }
    }

    // A self-signed placeholder certificate (length 1) is what the Keystore returns for a key
    // created without an attestation challenge; only a real chain is reported.
    fun attestationChain(keyAlias: String?): List<ByteArray>? {
        val chain = keyStore().getCertificateChain(LocalBiometricConstants.identityKeyAlias(keyAlias)) ?: return null
        if (chain.size < 2) return null
        return chain.map { it.encoded }
    }

    // --- Key properties ---

    // Hybrid master keys made by versions before 0.0.6 always required authentication, even for an
    // identity created with requireAuthentication: false, so read it from the key itself.
    fun masterKeyRequiresAuth(keyAlias: String?): Boolean {
        val key = keyStore().getKey(LocalBiometricConstants.masterKeyAlias(keyAlias), null) as? javax.crypto.SecretKey ?: return true
        val info = javax.crypto.SecretKeyFactory.getInstance(key.algorithm, LocalBiometricConstants.KEYSTORE_PROVIDER)
            .getKeySpec(key, KeyInfo::class.java) as KeyInfo
        return info.isUserAuthenticationRequired
    }

    fun keyInfo(privateKey: PrivateKey): KeyInfo =
        KeyFactory.getInstance(privateKey.algorithm, LocalBiometricConstants.KEYSTORE_PROVIDER)
            .getKeySpec(privateKey, KeyInfo::class.java)

    fun securityLevel(info: KeyInfo): IdentityKeySecurityLevel? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            return when (info.securityLevel) {
                KeyProperties.SECURITY_LEVEL_STRONGBOX -> IdentityKeySecurityLevel.STRONG_BOX
                KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT -> IdentityKeySecurityLevel.TRUSTED_ENVIRONMENT
                KeyProperties.SECURITY_LEVEL_SOFTWARE -> IdentityKeySecurityLevel.SOFTWARE
                KeyProperties.SECURITY_LEVEL_UNKNOWN_SECURE -> IdentityKeySecurityLevel.SECURE_HARDWARE
                else -> null
            }
        }
        @Suppress("DEPRECATION")
        return if (info.isInsideSecureHardware) IdentityKeySecurityLevel.SECURE_HARDWARE else IdentityKeySecurityLevel.SOFTWARE
    }

    private fun isSecureLevel(level: IdentityKeySecurityLevel?) =
        level != null && level != IdentityKeySecurityLevel.SOFTWARE

    // API 30+ reads the authenticator types from the key. Below 30 the plugin always created
    // biometric-only keys (configureAuth ignores useDeviceCredentials there), so a key that needs
    // authentication doesn't accept the device credential.
    fun allowsDeviceCredentials(info: KeyInfo): Boolean? {
        if (!info.isUserAuthenticationRequired) return null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return (info.userAuthenticationType and KeyProperties.AUTH_DEVICE_CREDENTIAL) != 0
        }
        return false
    }

    fun hasStrongBox(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)

    private fun isStrongBoxUnavailable(e: Throwable): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            generateSequence(e) { it.cause }.any { it is StrongBoxUnavailableException }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.R)
    private fun authTypes(useDeviceCredentials: Boolean): Int =
        if (useDeviceCredentials) KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL
        else KeyProperties.AUTH_BIOMETRIC_STRONG

    private fun configureAuth(builder: KeyGenParameterSpec.Builder, useDeviceCredentials: Boolean, invalidateOnEnrollment: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            builder.setUserAuthenticationParameters(0, authTypes(useDeviceCredentials))
        } else {
            @Suppress("DEPRECATION")
            builder.setUserAuthenticationValidityDurationSeconds(-1)
        }

        // minSdk is 24 (N), so setInvalidatedByBiometricEnrollment is always available.
        if (invalidateOnEnrollment) {
            builder.setInvalidatedByBiometricEnrollment(true)
        }
    }
}
