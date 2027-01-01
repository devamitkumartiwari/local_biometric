package com.amit.local_biometric

import androidx.biometric.BiometricPrompt
import java.security.*
import java.security.interfaces.ECPublicKey
import java.security.interfaces.RSAKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.MGF1ParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource
import javax.crypto.spec.SecretKeySpec

class LocalCryptographyProvider(private val manager: LocalBiometricManager) {

    companion object {
        // SHA-384 for P-384 keys (ES384), SHA-256 for everything else.
        fun signatureAlgorithm(publicKey: PublicKey): String = when (publicKey) {
            is ECPublicKey -> if (publicKey.params.curve.field.fieldSize > 256) "SHA384withECDSA" else "SHA256withECDSA"
            else -> "SHA256withRSA"
        }

        fun keySizeBits(publicKey: PublicKey): Long = when (publicKey) {
            is RSAKey -> publicKey.modulus.bitLength().toLong()
            is ECPublicKey -> publicKey.params.curve.field.fieldSize.toLong()
            else -> 0L
        }
    }

    // Hybrid EC enrollment: creates the ephemeral P-256 decryption key pair and a fresh AES-256 key
    // in app memory, and encrypts the decryption key's PKCS#8 bytes with it (AES-GCM). The caller
    // imports the AES key into the Keystore as decrypt-only (LocalBiometricManager.importMasterKey)
    // and must zero it afterwards. Needs no prompt, so enrollment can finish without touching the
    // old identity until everything that can be prepared up front has been.
    data class SealedDecryptionKey(val wrapped: ByteArray, val publicKey: ByteArray, val aesKey: ByteArray)

    fun sealDecryptionKey(): SealedDecryptionKey {
        val kpg = KeyPairGenerator.getInstance("EC")
        kpg.initialize(ECGenParameterSpec("secp256r1"), SecureRandom())
        val kp = kpg.generateKeyPair()

        val aesKey = ByteArray(LocalBiometricConstants.AES_KEY_SIZE).also { SecureRandom().nextBytes(it) }
        val iv = ByteArray(LocalBiometricConstants.GCM_IV_SIZE).also { SecureRandom().nextBytes(it) }
        val privBytes = kp.private.encoded
        return try {
            val encrypted = Cipher.getInstance("AES/GCM/NoPadding").run {
                init(Cipher.ENCRYPT_MODE, SecretKeySpec(aesKey, "AES"), GCMParameterSpec(LocalBiometricConstants.GCM_TAG_BITS, iv))
                doFinal(privBytes)
            }
            SealedDecryptionKey(iv + encrypted, kp.public.encoded, aesKey)
        } catch (e: Exception) {
            aesKey.fill(0)
            throw e
        } finally {
            privBytes.fill(0)
        }
    }

    fun getMasterCipherForDecryption(keyAlias: String?): Cipher? {
        val wrapped = manager.readIdentityFile(LocalBiometricConstants.ecWrappedFilename(keyAlias)) ?: return null
        if (wrapped.size < LocalBiometricConstants.GCM_IV_SIZE + 1) return null

        val iv = wrapped.copyOfRange(0, LocalBiometricConstants.GCM_IV_SIZE)
        val ks = KeyStore.getInstance(LocalBiometricConstants.KEYSTORE_PROVIDER).apply { load(null) }
        val masterKey = ks.getKey(LocalBiometricConstants.masterKeyAlias(keyAlias), null) as? SecretKey ?: return null

        return Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.DECRYPT_MODE, masterKey, GCMParameterSpec(LocalBiometricConstants.GCM_TAG_BITS, iv))
        }
    }

    // RSA-OAEP with SHA-256 as the main digest and MGF1-SHA-1, spelled out rather than left to
    // the transformation name: AndroidKeyStore only supports SHA-1 for MGF1 on keys created
    // without setMgf1Digests (API 34+), and this is what "OAEPWithSHA-256AndMGF1Padding" already
    // resolved to there. Servers must encrypt for Android with exactly these parameters (iOS and
    // macOS use MGF1-SHA-256; see doc/advanced.md).
    fun getRsaDecryptCipher(keyAlias: String?): Cipher {
        val entry = manager.privateKeyEntry(keyAlias) ?: throw IllegalStateException("Key not found")
        return Cipher.getInstance("RSA/ECB/OAEPPadding").apply {
            init(
                Cipher.DECRYPT_MODE,
                entry.privateKey,
                OAEPParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA1, PSource.PSpecified.DEFAULT)
            )
        }
    }

    fun prepareSignature(keyAlias: String?): BiometricPrompt.CryptoObject {
        val entry = manager.privateKeyEntry(keyAlias) ?: throw IllegalStateException("Key not found")
        val sig = Signature.getInstance(signatureAlgorithm(entry.certificate.publicKey))
        sig.initSign(entry.privateKey)
        return BiometricPrompt.CryptoObject(sig)
    }

    fun getPublicKey(keyAlias: String?): PublicKey {
        val entry = manager.privateKeyEntry(keyAlias) ?: throw IllegalStateException("Key not found")
        return entry.certificate.publicKey
    }

    // The HYBRID_EC decrypt path's public key: the ephemeral EC public key persisted alongside
    // the wrapped private key at enrollment (LocalBiometricConstants.ecPubFilename). Not secret,
    // so this is a plain file read -- no biometric prompt needed, letting getIdentityStatus
    // report it cheaply.
    fun getDecryptingPublicKey(keyAlias: String?): PublicKey? {
        val bytes = manager.readIdentityFile(LocalBiometricConstants.ecPubFilename(keyAlias)) ?: return null
        return try {
            KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(bytes))
        } catch (e: Exception) {
            null
        }
    }

    // Checked before prompting, so a malformed ciphertext doesn't cost the user a biometric scan.
    fun validateHybridPayload(data: ByteArray) {
        require(data.size > LocalBiometricConstants.EC_PUBKEY_SIZE + LocalBiometricConstants.GCM_TAG_BYTES) {
            "Payload is too short to be an ECIES ciphertext"
        }
        require(data[0] == 0x04.toByte()) { "Payload doesn't start with an uncompressed P-256 point" }
    }

    fun performHybridDecryption(keyAlias: String?, unwrapCipher: Cipher, data: ByteArray): ByteArray {
        val wrapped = manager.readIdentityFile(LocalBiometricConstants.ecWrappedFilename(keyAlias))
            ?: throw IllegalStateException("Wrapped decryption key missing")
        val encryptedKey = wrapped.copyOfRange(LocalBiometricConstants.GCM_IV_SIZE, wrapped.size)

        var privBytes: ByteArray? = null
        try {
            privBytes = unwrapCipher.doFinal(encryptedKey)
            val priv = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(privBytes))

            val ephemeralPubBytes = data.copyOfRange(0, LocalBiometricConstants.EC_PUBKEY_SIZE)
            val cipherWithTag = data.copyOfRange(LocalBiometricConstants.EC_PUBKEY_SIZE, data.size)

            val ephemeralPub = KeyFactory.getInstance("EC").generatePublic(
                X509EncodedKeySpec(wrapRawEcPub(ephemeralPubBytes))
            )

            val sharedSecret = KeyAgreement.getInstance("ECDH").run {
                init(priv)
                doPhase(ephemeralPub, true)
                generateSecret()
            }

            val derived = kdfX963(sharedSecret, LocalBiometricConstants.AES_KEY_SIZE + LocalBiometricConstants.GCM_IV_SIZE)
            val aesKeyBytes = derived.copyOfRange(0, LocalBiometricConstants.AES_KEY_SIZE)
            val gcmIv = derived.copyOfRange(LocalBiometricConstants.AES_KEY_SIZE, derived.size)

            return try {
                val aesKey = SecretKeySpec(aesKeyBytes, "AES")
                Cipher.getInstance("AES/GCM/NoPadding").run {
                    init(Cipher.DECRYPT_MODE, aesKey, GCMParameterSpec(LocalBiometricConstants.GCM_TAG_BITS, gcmIv))
                    doFinal(cipherWithTag)
                }
            } finally {
                aesKeyBytes.fill(0)
                gcmIv.fill(0)
                derived.fill(0)
                sharedSecret.fill(0)
            }
        } finally {
            privBytes?.fill(0)
        }
    }

    private fun wrapRawEcPub(raw: ByteArray): ByteArray {
        val header = byteArrayOf(
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A.toByte(), 0x86.toByte(),
            0x48.toByte(), 0xCE.toByte(), 0x3D.toByte(), 0x02.toByte(), 0x01.toByte(),
            0x06.toByte(), 0x08.toByte(), 0x2A.toByte(), 0x86.toByte(), 0x48.toByte(),
            0xCE.toByte(), 0x3D.toByte(), 0x03.toByte(), 0x01.toByte(), 0x07.toByte(),
            0x03.toByte(), 0x42.toByte(), 0x00.toByte()
        )
        return ByteArray(header.size + raw.size).apply {
            System.arraycopy(header, 0, this, 0, header.size)
            System.arraycopy(raw, 0, this, header.size, raw.size)
        }
    }

    private fun kdfX963(secret: ByteArray, length: Int): ByteArray {
        val md = MessageDigest.getInstance("SHA-256")
        val res = ByteArray(length)
        var off = 0
        var counter = 1
        while (off < length) {
            md.reset()
            md.update(secret)
            md.update(byteArrayOf((counter shr 24).toByte(), (counter shr 16).toByte(), (counter shr 8).toByte(), counter.toByte()))
            val hash = md.digest()
            val toCopy = minOf(hash.size, length - off)
            System.arraycopy(hash, 0, res, off, toCopy)
            off += toCopy
            counter++
        }
        return res
    }
}
