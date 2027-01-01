package com.amit.local_biometric

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Settings
import androidx.fragment.app.FragmentActivity
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import kotlinx.coroutines.*
import java.security.*
import javax.crypto.Cipher
import kotlin.coroutines.cancellation.CancellationException

class LocalBiometricPlugin : FlutterPlugin, LocalBiometricApi, ActivityAware {

    companion object {
        private const val MAX_BACKGROUND_RETRIES = 3
    }

    private lateinit var appContext: Context
    private var activity: FragmentActivity? = null
    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())

    private lateinit var identityManager: LocalBiometricManager
    private lateinit var cryptoProvider: LocalCryptographyProvider
    private lateinit var authenticator: LocalBiometricAuthenticator
    private lateinit var changeMonitor: LocalIdentityChangeMonitor
    private var changesChannel: EventChannel? = null
    private val retryObserver = LocalPendingAuthRetryObserver()

    // True when an Activity is attached but it isn't a FragmentActivity (e.g. the app's
    // MainActivity extends FlutterActivity instead of FlutterFragmentActivity). BiometricPrompt
    // needs a FragmentActivity, so prompt-issuing calls fail; this lets them say why.
    private var hostActivityIsNotFragment = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        identityManager = LocalBiometricManager(appContext)
        cryptoProvider = LocalCryptographyProvider(identityManager)
        authenticator = LocalBiometricAuthenticator(appContext)
        changeMonitor = LocalIdentityChangeMonitor(appContext, identityManager)

        LocalBiometricApi.setUp(binding.binaryMessenger, this)
        changesChannel = EventChannel(binding.binaryMessenger, "com.amit.local_biometric/changes").apply {
            setStreamHandler(changeMonitor)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        LocalBiometricApi.setUp(binding.binaryMessenger, null)
        changesChannel?.setStreamHandler(null)
        changesChannel = null
        scope.cancel()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity as? FragmentActivity
        hostActivityIsNotFragment = activity == null
        activity?.lifecycle?.addObserver(changeMonitor)
        activity?.lifecycle?.addObserver(retryObserver)
    }

    override fun onDetachedFromActivity() {
        activity?.lifecycle?.removeObserver(changeMonitor)
        activity?.lifecycle?.removeObserver(retryObserver)
        activity = null
        hostActivityIsNotFragment = false
    }

    private fun String?.orDefault(default: String): String = if (isNullOrBlank()) default else this

    private fun activityMissingMessage(): String =
        if (hostActivityIsNotFragment) "Activity required: MainActivity must extend FlutterFragmentActivity"
        else "Activity required"

    // Keystore key generation (seconds for RSA on StrongBox), Keystore lookups, file I/O and the
    // post-auth sign/doFinal are blocking binder/disk calls. Pigeon dispatches every method on
    // Dispatchers.Main, so run that work here instead of on the UI thread. Only
    // authenticator.authenticate() (BiometricPrompt) must stay on Main. JCA Signature/Cipher
    // objects aren't thread-bound, so preparing them here and using them after the prompt is safe.
    private suspend fun <T> io(block: () -> T): T = withContext(Dispatchers.IO) { block() }

    // Runs the crypto step that follows a successful prompt (sign()/doFinal()) on IO, and turns a
    // "key not unlocked" failure there into LocalKeyNotAuthorizedException (KEY_NOT_AUTHORIZED)
    // instead of UNKNOWN. See LocalBiometricErrorMapper.classifyPostPromptFailure.
    private suspend fun <T> afterPrompt(block: () -> T): T =
        try { io(block) } catch (e: Exception) { throw LocalBiometricErrorMapper.classifyPostPromptFailure(e) }

    // Totals non-matching attempts over every prompt one call shows (enrollment can show two, and
    // signing re-prompts after a pruned operation handle). Stays null if no prompt finished, so
    // failures before any prompt report failedAttempts = null rather than 0.
    private class PromptAttempts {
        var total: Long? = null
            private set
        fun add(count: Int) { total = (total ?: 0L) + count }
        fun add(outcome: LocalAuthOutcome.Success) = add(outcome.failedAttempts)
        fun addFrom(e: Throwable) { LocalBiometricErrorMapper.failedAttempts(e)?.let { add(it) } }
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    // --- API Implementation ---
    //
    // Every method here is `suspend` and returns its result directly (or throws), matching
    // Pigeon 28's default async-throws Kotlin codegen (see LocalBiometricApi.kt's generated
    // `interface LocalBiometricApi`). Note this plugin's own convention: recoverable failures
    // (wrong biometric, lockout, missing key, etc.) are reported *in-band* via the `code`/`error`
    // fields on the returned result object, not by throwing -- Pigeon-level thrown exceptions are
    // reserved for truly exceptional plugin-internal failures. This mirrors the previous
    // callback-based code's behavior (`callback(Result.success(ErrorResult(...)))`, never
    // `Result.failure(...)`), so this migration is a calling-convention change only, not a
    // behavior change.

    // Backs `persistAcrossBackgrounding`. `block` is the entire operation (prompt + crypto), run
    // fresh on every attempt -- never resumed mid-flight, since a backgrounded Cipher/Signature
    // CryptoObject is not guaranteed safely reusable. Bounded at MAX_BACKGROUND_RETRIES so a
    // device stuck rapidly backgrounding/foregrounding can't spin forever.
    private suspend fun <T> withBackgroundRetry(persist: Boolean?, isSystemCanceled: (T) -> Boolean, block: suspend () -> T): T {
        var result = block()
        if (persist != true) return result
        var attempts = 0
        while (isSystemCanceled(result) && attempts < MAX_BACKGROUND_RETRIES) {
            attempts++
            retryObserver.awaitResume()
            result = block()
        }
        return result
    }

    override suspend fun checkAvailability(): IdentityAvailability {
        val bm = androidx.biometric.BiometricManager.from(appContext)
        val canAuth = bm.canAuthenticate(androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG)

        val available = canAuth == androidx.biometric.BiometricManager.BIOMETRIC_SUCCESS
        val enrolled = canAuth != androidx.biometric.BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED &&
                      canAuth != androidx.biometric.BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE

        var reason = if (!available) LocalBiometricErrorMapper.biometricErrorName(canAuth) else null

        // Use raw integer codes for reliability across support library versions
        // 7: BIOMETRIC_ERROR_LOCKOUT, 9: BIOMETRIC_ERROR_LOCKOUT_PERMANENT
        if (canAuth == 7) reason = "lockedOut"
        if (canAuth == 9) reason = "lockedOutPermanent"

        // Strong is what key-backed prompts need; weak is enough for a weak presence check.
        // weakOnly is the "face unlock but no fingerprint" case apps want to detect.
        val weakOk = bm.canAuthenticate(androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK) ==
            androidx.biometric.BiometricManager.BIOMETRIC_SUCCESS

        return IdentityAvailability(
            canAuthenticate = available,
            hasEnrolledBiometrics = enrolled,
            availableBiometrics = authenticator.detectBiometricTypes(),
            reason = reason,
            hasStrongBiometric = available,
            hasWeakBiometric = weakOk || available,
            weakOnly = weakOk && !available
        )
    }

    override suspend fun enrollIdentity(
        keyAlias: String?,
        config: IdentityEnrollmentConfig?,
        keyFormat: IdentityKeyFormat,
        promptMessage: String?
    ): IdentityEnrollmentResult {
        val act = activity ?: return IdentityEnrollmentResult(code = IdentityError.UNKNOWN, error = activityMissingMessage())

        return withBackgroundRetry(config?.persistAcrossBackgrounding, { it.code == IdentityError.SYSTEM_CANCELED }) {
            val attempts = PromptAttempts()
            try {
                if (config?.failIfExists == true && io { identityManager.keyExists(keyAlias) }) {
                    return@withBackgroundRetry IdentityEnrollmentResult(code = IdentityError.KEY_ALREADY_EXISTS, error = "Identity already exists")
                }

                // Everything that can fail is checked, and the enforceBiometric prompt shown,
                // before the existing identity under this alias is touched. Earlier versions
                // replaced the old key first, so a canceled second prompt or a device without a
                // screen lock left the alias with no usable key.
                val spec = resolveKeySpec(config)
                io { checkEnrollmentPreconditions(spec, config?.requireHardwareBacked == true) }

                var authType: IdentityAuthType? = null
                if (config?.enforceBiometric == true) {
                    val outcome = authenticator.authenticate(
                        act, promptMessage.orDefault("Enroll Identity"), config.promptSubtitle, config.promptDescription,
                        config.cancelButtonText ?: "Cancel", spec.useDeviceCredentials, null,
                        fallbackText = config.fallbackButtonText
                    )
                    attempts.add(outcome)
                    authType = outcome.authType
                }

                io { createIdentity(keyAlias, spec, keyFormat) }
                    .copy(authenticationType = authType, failedAttempts = attempts.total)
            } catch (e: Exception) {
                attempts.addFrom(e)
                IdentityEnrollmentResult(
                    code = LocalBiometricErrorMapper.mapToIdentityError(e),
                    error = LocalBiometricErrorMapper.safeErrorMessage(e),
                    nativeErrorCode = LocalBiometricErrorMapper.nativeErrorCode(e),
                    failedAttempts = attempts.total
                )
            }
        }
    }

    private fun resolveKeySpec(config: IdentityEnrollmentConfig?): LocalKeySpec {
        val type = config?.signatureType ?: IdentitySignatureType.RSA
        val supported = if (type == IdentitySignatureType.RSA) LocalBiometricManager.SUPPORTED_RSA_SIZES else LocalBiometricManager.SUPPORTED_EC_SIZES
        val size = config?.keySize?.toInt() ?: supported.first()
        if (size !in supported) {
            throw LocalPreconditionException(IdentityError.NOT_SUPPORTED, "${type.name} key size $size is not supported (supported: $supported)")
        }
        return LocalKeySpec(
            type = type,
            keySize = size,
            enableDecryption = config?.enableDecryption ?: false,
            useDeviceCredentials = config?.useDeviceCredentials ?: false,
            invalidateOnEnrollment = config?.setInvalidatedByBiometricEnrollment ?: true,
            requireAuthentication = config?.requireAuthentication ?: true,
            unlockedDeviceRequired = config?.unlockedDeviceRequired ?: false,
            attestationChallenge = config?.attestationChallenge
        )
    }

    private fun checkEnrollmentPreconditions(spec: LocalKeySpec, requireHardwareBacked: Boolean) {
        if (spec.unlockedDeviceRequired && Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            throw LocalPreconditionException(IdentityError.NOT_SUPPORTED, "unlockedDeviceRequired needs Android 9 (API 28) or later")
        }
        if (spec.requireAuthentication) {
            val km = appContext.getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager
            if (!km.isDeviceSecure) {
                throw LocalPreconditionException(IdentityError.PASSCODE_NOT_SET, "A screen lock is required to create a key that needs authentication")
            }
            // A per-use key that a biometric must unlock can't be generated without an enrolled
            // class 3 biometric. Below API 30 that's every authenticated key, since the
            // device-credential option needs setUserAuthenticationParameters.
            val biometricOnly = !spec.useDeviceCredentials || Build.VERSION.SDK_INT < Build.VERSION_CODES.R
            if (biometricOnly) {
                val bm = androidx.biometric.BiometricManager.from(appContext)
                val code = bm.canAuthenticate(androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG)
                if (code == androidx.biometric.BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED ||
                    code == androidx.biometric.BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE) {
                    val (err, msg) = LocalBiometricErrorMapper.mapBiometricManagerError(code, IdentityBiometricStrength.STRONG)
                    throw LocalPreconditionException(err, msg)
                }
            }
        }
        if (requireHardwareBacked && !identityManager.isHardwareBacked(spec)) {
            throw LocalPreconditionException(IdentityError.NOT_SUPPORTED, "This device can't keep this key in secure hardware")
        }
    }

    // Blocking (run on IO). Replaces whatever was under the alias -- including a stale hybrid
    // master key and files from an earlier ECDSA+decryption enrollment, which used to survive a
    // sign-only re-enrollment and keep reporting isHybridMode -- and rolls back on failure.
    private fun createIdentity(keyAlias: String?, spec: LocalKeySpec, keyFormat: IdentityKeyFormat): IdentityEnrollmentResult {
        identityManager.deleteIdentity(keyAlias)
        try {
            val kp = identityManager.generateIdentityKey(keyAlias, spec)
            var decryptPub: PublicKey? = null
            if (spec.enableDecryption && spec.type == IdentitySignatureType.ECDSA) {
                val sealed = cryptoProvider.sealDecryptionKey()
                try {
                    identityManager.importMasterKey(keyAlias, sealed.aesKey, spec)
                } finally {
                    sealed.aesKey.fill(0)
                }
                identityManager.writeIdentityFile(LocalBiometricConstants.ecWrappedFilename(keyAlias), sealed.wrapped)
                identityManager.writeIdentityFile(LocalBiometricConstants.ecPubFilename(keyAlias), sealed.publicKey)
                decryptPub = KeyFactory.getInstance("EC").generatePublic(java.security.spec.X509EncodedKeySpec(sealed.publicKey))
            }
            val level = try { identityManager.securityLevel(identityManager.keyInfo(kp.private)) } catch (_: Exception) { null }
            return buildEnrollmentResponse(kp.public, keyFormat, decryptPub, null).copy(
                securityLevel = level,
                attestationCertificateChain = if (spec.attestationChallenge != null) identityManager.attestationChain(keyAlias) else null
            )
        } catch (e: Exception) {
            try { identityManager.deleteIdentity(keyAlias) } catch (_: Exception) {}
            throw e
        }
    }

    override suspend fun signPayload(
        payload: String,
        keyAlias: String?,
        config: IdentitySignatureConfig?,
        signatureFormat: IdentitySignatureFormat,
        keyFormat: IdentityKeyFormat,
        promptMessage: String?
    ): IdentitySignatureResult {
        return signPayloadInternal(payload.toByteArray(Charsets.UTF_8), keyAlias, config, signatureFormat, keyFormat, promptMessage)
    }

    override suspend fun signPayloadBytes(
        payload: ByteArray,
        keyAlias: String?,
        config: IdentitySignatureConfig?,
        signatureFormat: IdentitySignatureFormat,
        keyFormat: IdentityKeyFormat,
        promptMessage: String?
    ): IdentitySignatureResult {
        return signPayloadInternal(payload, keyAlias, config, signatureFormat, keyFormat, promptMessage)
    }

    // Blocking. Whether this identity's key needs a prompt at all: false only for keys created
    // with requireAuthentication: false, which are used directly, with no BiometricPrompt.
    private fun identityRequiresAuth(alias: String?): Boolean {
        val entry = identityManager.privateKeyEntry(alias) ?: throw identityNotFound()
        return identityManager.keyInfo(entry.privateKey).isUserAuthenticationRequired
    }

    private fun identityNotFound() = LocalPreconditionException(IdentityError.KEY_NOT_FOUND, "Identity not found")

    private suspend fun signPayloadInternal(
        data: ByteArray,
        alias: String?,
        config: IdentitySignatureConfig?,
        sigFormat: IdentitySignatureFormat,
        keyFormat: IdentityKeyFormat,
        prompt: String?
    ): IdentitySignatureResult {
        val act = activity ?: return IdentitySignatureResult(code = IdentityError.UNKNOWN, error = activityMissingMessage())
        return withBackgroundRetry(config?.persistAcrossBackgrounding, { it.code == IdentityError.SYSTEM_CANCELED }) {
            val attempts = PromptAttempts()
            try {
                val needsAuth = io { identityRequiresAuth(alias) }
                val allowCreds = config?.allowDeviceCredentials ?: false

                if (!needsAuth) {
                    val (sigBytes, pub) = io {
                        val sig = cryptoProvider.prepareSignature(alias).signature!!
                        sig.update(data)
                        sig.sign() to cryptoProvider.getPublicKey(alias)
                    }
                    return@withBackgroundRetry buildSignatureResponse(sigBytes, pub, sigFormat, keyFormat, null)
                }

                var attempt = 0
                var response: IdentitySignatureResult
                while (true) {
                    try {
                        val crypto = io { cryptoProvider.prepareSignature(alias) }
                        val outcome = authenticator.authenticate(
                            act, prompt.orDefault("Sign"), config?.promptSubtitle, config?.promptDescription,
                            config?.cancelButtonText ?: "Cancel", allowCreds, crypto, fallbackText = config?.fallbackButtonText
                        )
                        attempts.add(outcome)

                        val (sigBytes, pub) = afterPrompt {
                            val sig = outcome.cryptoObject!!.signature!!
                            sig.update(data)
                            sig.sign() to cryptoProvider.getPublicKey(alias)
                        }
                        response = buildSignatureResponse(sigBytes, pub, sigFormat, keyFormat, outcome.authType)
                            .copy(failedAttempts = attempts.total)
                        break
                    } catch (e: Exception) {
                        if (attempt < 1 && LocalBiometricErrorMapper.isPrunedOperationError(e)) {
                            attempt++
                            continue
                        }
                        throw e
                    }
                }
                response
            } catch (e: Exception) {
                attempts.addFrom(e)
                IdentitySignatureResult(
                    code = LocalBiometricErrorMapper.mapToIdentityError(e),
                    error = LocalBiometricErrorMapper.safeErrorMessage(e),
                    nativeErrorCode = LocalBiometricErrorMapper.nativeErrorCode(e),
                    failedAttempts = attempts.total
                )
            }
        }
    }

    override suspend fun decryptPayload(
        payload: String,
        keyAlias: String?,
        payloadFormat: IdentityPayloadFormat,
        config: IdentityDecryptConfig?,
        promptMessage: String?
    ): IdentityDecryptResult =
        decryptInternal({ LocalBiometricFormatUtils.parsePayload(payload, payloadFormat) }, keyAlias, config, promptMessage, asText = true)

    override suspend fun decryptPayloadBytes(
        payload: ByteArray,
        keyAlias: String?,
        config: IdentityDecryptConfig?,
        promptMessage: String?
    ): IdentityDecryptResult =
        decryptInternal({ payload }, keyAlias, config, promptMessage, asText = false)

    // The ciphertext is decoded and sanity-checked before any prompt, so a malformed payload
    // returns invalidInput without costing the user a biometric scan (the RSA path used to decode
    // it only after the prompt).
    private suspend fun decryptInternal(
        ciphertext: () -> ByteArray,
        keyAlias: String?,
        config: IdentityDecryptConfig?,
        promptMessage: String?,
        asText: Boolean
    ): IdentityDecryptResult {
        val act = activity ?: return IdentityDecryptResult(code = IdentityError.UNKNOWN, error = activityMissingMessage())
        return withBackgroundRetry(config?.persistAcrossBackgrounding, { it.code == IdentityError.SYSTEM_CANCELED }) {
            val attempts = PromptAttempts()
            try {
                val data = io { ciphertext() }
                val mode = io { identityManager.inferKeyMode(keyAlias) } ?: throw identityNotFound()
                val allowCreds = config?.allowDeviceCredentials ?: false
                val prompt = promptMessage.orDefault("Decrypt")

                suspend fun unlock(cipher: Cipher, needsAuth: Boolean): Pair<Cipher, IdentityAuthType?> {
                    if (!needsAuth) return cipher to null
                    val outcome = authenticator.authenticate(
                        act, prompt, config?.promptSubtitle, config?.promptDescription, config?.cancelButtonText ?: "Cancel",
                        allowCreds, androidx.biometric.BiometricPrompt.CryptoObject(cipher), fallbackText = config?.fallbackButtonText
                    )
                    attempts.add(outcome)
                    return outcome.cryptoObject!!.cipher!! to outcome.authType
                }

                val (plaintext, authType) = when (mode) {
                    LocalKeyMode.RSA -> {
                        val (cipher, needsAuth) = io {
                            val pub = cryptoProvider.getPublicKey(keyAlias)
                            val expected = (LocalCryptographyProvider.keySizeBits(pub) / 8).toInt()
                            require(data.size == expected) { "RSA ciphertext must be $expected bytes, got ${data.size}" }
                            cryptoProvider.getRsaDecryptCipher(keyAlias) to identityRequiresAuth(keyAlias)
                        }
                        val (unlocked, auth) = unlock(cipher, needsAuth)
                        afterPrompt { unlocked.doFinal(data) } to auth
                    }
                    LocalKeyMode.HYBRID_EC -> {
                        val (cipher, needsAuth) = io {
                            cryptoProvider.validateHybridPayload(data)
                            val c = cryptoProvider.getMasterCipherForDecryption(keyAlias) ?: throw SecurityException("Master key missing")
                            c to identityManager.masterKeyRequiresAuth(keyAlias)
                        }
                        val (unlocked, auth) = unlock(cipher, needsAuth)
                        afterPrompt { cryptoProvider.performHybridDecryption(keyAlias, unlocked, data) } to auth
                    }
                    LocalKeyMode.EC_SIGN_ONLY ->
                        throw LocalPreconditionException(IdentityError.NOT_SUPPORTED, "Identity was created without enableDecryption")
                }
                IdentityDecryptResult(
                    decryptedData = if (asText) String(plaintext, Charsets.UTF_8) else null,
                    decryptedBytes = plaintext,
                    code = IdentityError.SUCCESS,
                    authenticationType = authType,
                    failedAttempts = attempts.total
                )
            } catch (e: Exception) {
                attempts.addFrom(e)
                IdentityDecryptResult(
                    code = LocalBiometricErrorMapper.mapToIdentityError(e),
                    error = LocalBiometricErrorMapper.safeErrorMessage(e),
                    nativeErrorCode = LocalBiometricErrorMapper.nativeErrorCode(e),
                    failedAttempts = attempts.total
                )
            }
        }
    }

    override suspend fun revokeIdentity(keyAlias: String?): Boolean = io {
        identityManager.deleteIdentity(keyAlias)
        !identityManager.keyExists(keyAlias)
    }

    override suspend fun revokeAllIdentities(): Boolean = io { identityManager.deleteAllIdentities() }

    override suspend fun listIdentityAliases(): List<String?> = io {
        try {
            identityManager.listAliases()
        } catch (e: Exception) {
            throw keystoreUnavailable(e)
        }
    }

    override suspend fun supportedKeySizes(type: IdentitySignatureType): List<Long> =
        (if (type == IdentitySignatureType.RSA) LocalBiometricManager.SUPPORTED_RSA_SIZES else LocalBiometricManager.SUPPORTED_EC_SIZES)
            .map { it.toLong() }

    // A Keystore that can't be read is reported as an error, not as "no identity": apps treating
    // that as a missing key would re-enroll and lose the real one. Retry before concluding.
    private fun keystoreUnavailable(e: Exception) =
        FlutterError("notAvailable", "Android Keystore unavailable: ${LocalBiometricErrorMapper.safeErrorMessage(e)}", null)

    override suspend fun getIdentityStatus(keyAlias: String?, checkValidity: Boolean, keyFormat: IdentityKeyFormat): IdentityInfo = io {
        getIdentityStatusBlocking(keyAlias, checkValidity, keyFormat)
    }

    private fun getIdentityStatusBlocking(keyAlias: String?, checkValidity: Boolean, keyFormat: IdentityKeyFormat): IdentityInfo {
        val entry = try {
            if (!identityManager.keyExists(keyAlias)) return IdentityInfo(exists = false)
            identityManager.privateKeyEntry(keyAlias) ?: return IdentityInfo(exists = false)
        } catch (e: java.security.UnrecoverableKeyException) {
            // Seen on some devices for a key the Keystore has permanently invalidated.
            return IdentityInfo(exists = true, isValid = false)
        } catch (e: Exception) {
            throw keystoreUnavailable(e)
        }

        try {
            val pub = entry.certificate.publicKey
            val info = identityManager.keyInfo(entry.privateKey)
            val mode = identityManager.inferKeyMode(keyAlias)
            val decryptPub = if (mode == LocalKeyMode.HYBRID_EC) cryptoProvider.getDecryptingPublicKey(keyAlias) else null

            return IdentityInfo(
                exists = true,
                // Without checkValidity this stays true, as before: only a real initSign/init
                // probe (no prompt) can tell an invalidated key from a valid one.
                isValid = if (checkValidity) isIdentityStillValid(keyAlias, mode) else true,
                algorithm = pub.algorithm,
                keySize = LocalCryptographyProvider.keySizeBits(pub),
                isHybridMode = mode == LocalKeyMode.HYBRID_EC,
                publicKey = LocalBiometricFormatUtils.formatOutput(pub.encoded, keyFormat).value,
                decryptingPublicKey = decryptPub?.let { LocalBiometricFormatUtils.formatOutput(it.encoded, keyFormat).value },
                decryptingAlgorithm = decryptPub?.algorithm,
                decryptingKeySize = decryptPub?.let { LocalCryptographyProvider.keySizeBits(it) },
                securityLevel = identityManager.securityLevel(info),
                requiresAuthentication = info.isUserAuthenticationRequired,
                invalidatedByBiometricEnrollment = if (info.isUserAuthenticationRequired) info.isInvalidatedByBiometricEnrollment else false,
                allowsDeviceCredentials = identityManager.allowsDeviceCredentials(info),
                attestationCertificateChain = identityManager.attestationChain(keyAlias)
            )
        } catch (e: FlutterError) {
            throw e
        } catch (e: Exception) {
            throw keystoreUnavailable(e)
        }
    }

    // Initializing a Signature/Cipher with the key shows no prompt but throws
    // KeyPermanentlyInvalidatedException once the Keystore has invalidated it (new biometric
    // enrolled, screen lock removed). earlier versions always reported isValid = true.
    private fun isIdentityStillValid(keyAlias: String?, mode: LocalKeyMode?): Boolean {
        fun invalidated(e: Throwable) = generateSequence(e) { it.cause }.any {
            it is android.security.keystore.KeyPermanentlyInvalidatedException || it is java.security.UnrecoverableKeyException
        }
        try {
            cryptoProvider.prepareSignature(keyAlias)
            if (mode == LocalKeyMode.HYBRID_EC) cryptoProvider.getMasterCipherForDecryption(keyAlias)
        } catch (e: Exception) {
            if (invalidated(e)) return false
            throw e
        }
        return true
    }

    override suspend fun verifyPresence(promptMessage: String, config: PresencePromptConfig?): PresencePromptResult {
        val act = activity ?: return PresencePromptResult(success = false, error = activityMissingMessage(), code = IdentityError.PROMPT_ERROR)
        return withBackgroundRetry(config?.persistAcrossBackgrounding, { it.code == IdentityError.SYSTEM_CANCELED }) {
            try {
                val allowCreds = config?.allowDeviceCredentials ?: false
                val sensitive = config?.sensitiveTransaction ?: false
                val strength = config?.biometricStrength ?: IdentityBiometricStrength.STRONG
                val outcome = authenticator.authenticate(
                    act, promptMessage.orDefault("Authenticate"), config?.subtitle, config?.promptDescription,
                    config?.cancelButtonText ?: "Cancel", allowCreds, null, sensitive, strength, config?.fallbackButtonText
                )
                PresencePromptResult(success = true, code = IdentityError.SUCCESS, authenticationType = outcome.authType, failedAttempts = outcome.failedAttempts.toLong())
            } catch (e: Exception) {
                PresencePromptResult(
                    success = false,
                    error = LocalBiometricErrorMapper.safeErrorMessage(e),
                    code = LocalBiometricErrorMapper.mapToIdentityError(e),
                    nativeErrorCode = LocalBiometricErrorMapper.nativeErrorCode(e),
                    failedAttempts = LocalBiometricErrorMapper.failedAttempts(e)?.toLong()
                )
            }
        }
    }

    override suspend fun isDeviceSecure(): Boolean {
        val km = appContext.getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager
        return km.isDeviceSecure
    }

    override suspend fun acknowledgeIdentityChange() {
        changeMonitor.acknowledgeChange()
    }

    override suspend fun stopAuthentication(): Boolean {
        return authenticator.stopAuthentication()
    }

    // Opens the system's biometric enrollment screen, falling back step by step on older Android
    // versions or OEM builds that don't offer the newer screen. Uses the activity when attached so
    // the screen opens in the app's task; otherwise the app context with a new task.
    override suspend fun openBiometricEnrollment(strength: IdentityBiometricStrength): Boolean {
        val intents = mutableListOf<Intent>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val allowed = if (strength == IdentityBiometricStrength.STRONG) androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
                else androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK
            intents += Intent(Settings.ACTION_BIOMETRIC_ENROLL).putExtra(Settings.EXTRA_BIOMETRIC_AUTHENTICATORS_ALLOWED, allowed)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            intents += Intent(Settings.ACTION_FINGERPRINT_ENROLL)
        }
        intents += Intent(Settings.ACTION_SECURITY_SETTINGS)

        val launcher: Context = activity ?: appContext
        for (intent in intents) {
            if (launcher !is android.app.Activity) intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                launcher.startActivity(intent)
                return true
            } catch (e: ActivityNotFoundException) {
                // Not offered on this device; try the next screen.
            } catch (e: SecurityException) {
                // Some OEM builds guard these screens; try the next one.
            }
        }
        return false
    }

    private fun buildEnrollmentResponse(pub: PublicKey, format: IdentityKeyFormat, decryptPub: PublicKey?, authType: IdentityAuthType?): IdentityEnrollmentResult {
        val formatted = LocalBiometricFormatUtils.formatOutput(pub.encoded, format)
        return IdentityEnrollmentResult(
            publicKey = formatted.value,
            publicKeyBytes = pub.encoded,
            code = IdentityError.SUCCESS,
            algorithm = pub.algorithm,
            keySize = LocalCryptographyProvider.keySizeBits(pub),
            decryptingPublicKey = decryptPub?.let { LocalBiometricFormatUtils.formatOutput(it.encoded, format).value },
            isHybridMode = decryptPub != null,
            authenticationType = authType
        )
    }

    private fun buildSignatureResponse(sig: ByteArray, pub: PublicKey, format: IdentitySignatureFormat, keyFormat: IdentityKeyFormat, authType: IdentityAuthType?): IdentitySignatureResult {
        val sigStr = if (format == IdentitySignatureFormat.HEX) LocalBiometricFormatUtils.bytesToHex(sig) else android.util.Base64.encodeToString(sig, android.util.Base64.NO_WRAP)
        return IdentitySignatureResult(
            signature = sigStr,
            signatureBytes = sig,
            publicKey = LocalBiometricFormatUtils.formatOutput(pub.encoded, keyFormat).value,
            code = IdentityError.SUCCESS,
            algorithm = pub.algorithm,
            keySize = LocalCryptographyProvider.keySizeBits(pub),
            authenticationType = authType
        )
    }
}
