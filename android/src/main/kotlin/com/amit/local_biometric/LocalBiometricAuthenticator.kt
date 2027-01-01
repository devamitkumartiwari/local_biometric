package com.amit.local_biometric

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

sealed interface LocalAuthOutcome {
    // failedAttempts: non-matching fingers/faces reported via onAuthenticationFailed() before the
    // prompt succeeded.
    data class Success(
        val cryptoObject: BiometricPrompt.CryptoObject?,
        val authType: IdentityAuthType,
        val failedAttempts: Int = 0
    ) : LocalAuthOutcome
}

// A terminal BiometricPrompt error. Keeps the raw error code as the cause's message, which is the
// shape LocalBiometricErrorMapper.mapToIdentityError has always read, and adds the mismatch count
// so error results can report failedAttempts too. negativeIsFallback: the prompt's negative button
// was the caller's fallbackButtonText, so ERROR_NEGATIVE_BUTTON (13) means userFallback rather
// than userCanceled.
class LocalAuthError(message: String, val rawCode: Int, val failedAttempts: Int, val negativeIsFallback: Boolean = false) :
    SecurityException(message, Throwable(rawCode.toString()))

class LocalBiometricAuthenticator(private val context: Context) {

    private class AttemptCounter { var failed = 0 }

    private var currentPrompt: BiometricPrompt? = null
    private var currentContinuation: kotlinx.coroutines.CancellableContinuation<LocalAuthOutcome.Success>? = null
    private var currentAttempts: AttemptCounter? = null

    // Lists biometric *hardware*. Android has no public API saying which modality is class 3
    // (strong), so FACE is listed even when face unlock is weak and can't unlock a key. Callers
    // should use IdentityAvailability.hasStrongBiometric for that decision (see checkAvailability).
    fun detectBiometricTypes(): List<IdentityBiometricType> {
        val pm = context.packageManager
        val bm = BiometricManager.from(context)
        if (bm.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) != BiometricManager.BIOMETRIC_SUCCESS) return emptyList()

        val types = mutableListOf<IdentityBiometricType>()
        if (pm.hasSystemFeature(PackageManager.FEATURE_FACE)) types.add(IdentityBiometricType.FACE)
        if (pm.hasSystemFeature(PackageManager.FEATURE_FINGERPRINT)) types.add(IdentityBiometricType.FINGERPRINT)
        if (pm.hasSystemFeature(PackageManager.FEATURE_IRIS)) types.add(IdentityBiometricType.IRIS)

        return types
    }

    suspend fun authenticate(
        activity: FragmentActivity,
        title: String,
        subtitle: String?,
        description: String?,
        cancelText: String,
        allowDeviceCredentials: Boolean,
        cryptoObject: BiometricPrompt.CryptoObject?,
        sensitiveTransaction: Boolean = false,
        strength: IdentityBiometricStrength = IdentityBiometricStrength.STRONG,
        fallbackText: String? = null
    ): LocalAuthOutcome.Success = suspendCancellableCoroutine { cont ->
        currentContinuation = cont
        val attempts = AttemptCounter()
        currentAttempts = attempts
        // A CryptoObject-bound prompt must always be BIOMETRIC_STRONG (Keystore keys only accept
        // class-3 auth), whatever the caller asked for.
        val effectiveStrength = if (cryptoObject != null) IdentityBiometricStrength.STRONG else strength
        val auths = getAuthenticators(allowDeviceCredentials, effectiveStrength)
        val credentialAllowed = (auths and BiometricManager.Authenticators.DEVICE_CREDENTIAL) != 0
        // The fallback button takes the negative button's place, which only exists when the
        // device credential isn't offered (androidx throws if both are set).
        val fallback = fallbackText?.takeIf { it.isNotBlank() && !credentialAllowed }
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                if (cont.isActive) cont.resume(LocalAuthOutcome.Success(result.cryptoObject, mapAuthType(result.authenticationType), attempts.failed))
                clearIfCurrent(cont)
            }
            override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                if (cont.isActive) cont.resumeWithException(LocalAuthError("$errString", errorCode, attempts.failed, fallback != null))
                clearIfCurrent(cont)
            }
            // Non-terminal: a finger/face was read but didn't match; the prompt stays open.
            override fun onAuthenticationFailed() {
                attempts.failed++
            }
        }

        val promptInfo = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title.ifBlank { "Authenticate" })
            .setAllowedAuthenticators(auths)
            .apply {
                if (!subtitle.isNullOrBlank()) setSubtitle(subtitle)
                if (!description.isNullOrBlank()) setDescription(description)
                if (sensitiveTransaction) setConfirmationRequired(true)
                // androidx throws if a negative button is set while device credential is allowed.
                if (!credentialAllowed) {
                    setNegativeButtonText(fallback ?: cancelText.ifBlank { "Cancel" })
                }
            }
            .build()

        activity.runOnUiThread {
            try {
                applyAppCompatThemeIfNeeded(activity)
                val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(activity), callback)
                currentPrompt = prompt
                if (cryptoObject != null) prompt.authenticate(promptInfo, cryptoObject)
                else prompt.authenticate(promptInfo)
            } catch (e: Exception) {
                if (cont.isActive) cont.resumeWithException(e)
                clearIfCurrent(cont)
            }
        }

        cont.invokeOnCancellation { clearIfCurrent(cont) }
    }

    private fun clearIfCurrent(cont: kotlinx.coroutines.CancellableContinuation<*>) {
        if (currentContinuation === cont) {
            currentContinuation = null
            currentPrompt = null
            currentAttempts = null
        }
    }

    // androidx.biometric shows its own fingerprint dialog (an AppCompat dialog) instead of the
    // system BiometricPrompt on API < 28, and on some API 28 devices. That dialog crashes or renders
    // wrongly under a non-AppCompat theme such as Flutter's default NormalTheme, so give the
    // activity an AppCompat theme there. Everywhere else, and when the app already uses an AppCompat
    // theme, leave the app's own theme untouched: setTheme() on the host activity is a visible side
    // effect for the app.
    private fun applyAppCompatThemeIfNeeded(activity: FragmentActivity) {
        if (Build.VERSION.SDK_INT > Build.VERSION_CODES.P) return
        val attrs = activity.obtainStyledAttributes(androidx.appcompat.R.styleable.AppCompatTheme)
        val isAppCompat = try {
            attrs.hasValue(androidx.appcompat.R.styleable.AppCompatTheme_windowActionBar)
        } finally {
            attrs.recycle()
        }
        if (!isAppCompat) activity.setTheme(androidx.appcompat.R.style.Theme_AppCompat_Light_DarkActionBar)
    }

    // Resumes the in-flight authenticate() call, if any, with a `userCanceled`-coded failure
    // (raw code "10", the same one BiometricPrompt itself uses for a user-pressed cancel button)
    // *before* telling BiometricPrompt to dismiss. This disambiguates an explicit
    // stopAuthentication() call from BiometricPrompt's own `ERROR_CANCELED` (5), which *also*
    // fires when the system dismisses the prompt because the app was backgrounded (mapped
    // separately, to `systemCanceled`, in LocalBiometricErrorMapper) -- both would otherwise
    // arrive as the exact same raw error code with no way to tell them apart.
    fun stopAuthentication(): Boolean {
        val cont = currentContinuation ?: return false
        val prompt = currentPrompt
        val failed = currentAttempts?.failed ?: 0
        currentContinuation = null
        currentPrompt = null
        currentAttempts = null
        if (cont.isActive) {
            cont.resumeWithException(LocalAuthError("Stopped by caller", BiometricPrompt.ERROR_USER_CANCELED, failed))
        }
        prompt?.cancelAuthentication()
        return true
    }

    // Allowed-authenticator combinations per androidx.biometric's PromptInfo rules:
    // - BIOMETRIC_STRONG | DEVICE_CREDENTIAL is only supported on API 30+, so below 30 a STRONG
    //   request with credentials silently falls back to biometric-only (unchanged behavior).
    // - BIOMETRIC_WEAK | DEVICE_CREDENTIAL is supported on every API level, so a WEAK presence
    //   check (never a crypto one -- see authenticate()) can offer PIN/pattern fallback below 30.
    fun getAuthenticators(allowDeviceCredentials: Boolean, strength: IdentityBiometricStrength = IdentityBiometricStrength.STRONG): Int {
        val bio = if (strength == IdentityBiometricStrength.STRONG) BiometricManager.Authenticators.BIOMETRIC_STRONG else BiometricManager.Authenticators.BIOMETRIC_WEAK
        if (!allowDeviceCredentials) return bio
        val credentialSupported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R || strength == IdentityBiometricStrength.WEAK
        return if (credentialSupported) bio or BiometricManager.Authenticators.DEVICE_CREDENTIAL else bio
    }

    private fun mapAuthType(type: Int): IdentityAuthType {
        return when (type) {
            BiometricPrompt.AUTHENTICATION_RESULT_TYPE_BIOMETRIC -> IdentityAuthType.BIOMETRIC
            BiometricPrompt.AUTHENTICATION_RESULT_TYPE_DEVICE_CREDENTIAL -> IdentityAuthType.CREDENTIAL
            else -> IdentityAuthType.UNKNOWN
        }
    }
}
