package com.amit.local_biometric

import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.UserNotAuthenticatedException
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt

// Thrown when the prompt reported success but the Keystore key still refused the operation
// (sign()/doFinal() failing with "Key user not authenticated"). Seen on some OEM phones.
class LocalKeyNotAuthorizedException(cause: Throwable) :
    Exception("Authentication succeeded but the key was not unlocked: ${cause.message ?: cause.javaClass.simpleName}", cause)

// A check that runs before any prompt failed: the identity is missing, can't decrypt, or (for
// enrollIdentity, before the existing identity is touched) there's no screen lock, no usable
// biometric, or an unsupported key size or option. Carries its own IdentityError.
class LocalPreconditionException(val code: IdentityError, message: String) : Exception(message)

object LocalBiometricErrorMapper {

    private val keystoreCodeRegex = Regex("""Keystore code: (-?\d+)""")

    fun mapToIdentityError(e: Throwable): IdentityError {
        if (e is LocalKeyNotAuthorizedException) return IdentityError.KEY_NOT_AUTHORIZED
        if (e is LocalPreconditionException) return e.code
        // BiometricPrompt.ERROR_NEGATIVE_BUTTON on a prompt whose negative button was the
        // caller's fallbackButtonText.
        if (e is LocalAuthError && e.rawCode == 13 && e.negativeIsFallback) return IdentityError.USER_FALLBACK
        if (e is SecurityException) {
            val codeStr = e.cause?.message ?: ""
            when (codeStr) {
                "7" -> return IdentityError.LOCKED_OUT // BiometricPrompt.ERROR_LOCKOUT (Temporary 30s)
                "9" -> return IdentityError.LOCKED_OUT_PERMANENT // BiometricPrompt.ERROR_LOCKOUT_PERMANENT
                "10" -> return IdentityError.USER_CANCELED // BiometricPrompt.ERROR_USER_CANCELED
                "13" -> return IdentityError.USER_CANCELED // BiometricPrompt.ERROR_NEGATIVE_BUTTON
                "11" -> return IdentityError.NOT_ENROLLED // BiometricPrompt.ERROR_NO_BIOMETRICS
                "12" -> return IdentityError.NOT_SUPPORTED // BiometricPrompt.ERROR_HW_NOT_PRESENT
                "1" -> return IdentityError.NOT_AVAILABLE // BiometricPrompt.ERROR_HW_UNAVAILABLE
                "14" -> return IdentityError.PASSCODE_NOT_SET // BiometricPrompt.ERROR_NO_DEVICE_CREDENTIAL
                "2" -> return IdentityError.UNABLE_TO_PROCESS // BiometricPrompt.ERROR_UNABLE_TO_PROCESS
                "3" -> return IdentityError.TIMEOUT // BiometricPrompt.ERROR_TIMEOUT
                // BiometricPrompt.ERROR_NO_SPACE: no room to store a new template. Only expected
                // while enrolling a biometric, which this plugin never does.
                "4" -> return IdentityError.PROMPT_ERROR
                // BiometricPrompt.ERROR_VENDOR: OEM-specific. Some phones report face-unlock
                // problems this way; nativeErrorCode/error carry the details.
                "8" -> return IdentityError.VENDOR_ERROR
                "15" -> return IdentityError.SECURITY_UPDATE_REQUIRED // BiometricPrompt.ERROR_SECURITY_UPDATE_REQUIRED
                // BiometricPrompt.ERROR_CANCELED: fires when the system dismisses the prompt out
                // from under the app (e.g. the app was backgrounded mid-prompt). An explicit
                // stopAuthentication() call is resumed directly with code "10" *before* this
                // code can fire (see LocalBiometricAuthenticator.stopAuthentication), so any "5"
                // that actually reaches here was system-initiated, not caller-initiated.
                "5" -> return IdentityError.SYSTEM_CANCELED
            }
        }
        
        return when (e) {
            is KeyPermanentlyInvalidatedException -> IdentityError.KEY_INVALIDATED
            is java.security.UnrecoverableKeyException -> IdentityError.KEY_INVALIDATED
            is java.security.KeyStoreException -> IdentityError.UNKNOWN
            is SecurityException -> {
                val message = e.message ?: ""
                when {
                    message.contains("userCanceled", ignoreCase = true) || message.contains("User canceled", ignoreCase = true) -> IdentityError.USER_CANCELED
                    message.contains("LOCKED_OUT_PERMANENT", ignoreCase = true) -> IdentityError.LOCKED_OUT_PERMANENT
                    message.contains("LOCKED_OUT", ignoreCase = true) -> IdentityError.LOCKED_OUT
                    else -> IdentityError.UNKNOWN
                }
            }
            is IllegalArgumentException -> IdentityError.INVALID_INPUT
            else -> IdentityError.UNKNOWN
        }
    }

    fun safeErrorMessage(e: Throwable): String {
        return e.message ?: e.javaClass.simpleName
    }

    // The platform's own code, so apps can log cases this mapper doesn't cover: the raw
    // BiometricPrompt error code for prompt errors, otherwise the exception class name (with the
    // internal Keystore code when the message includes one, e.g. "KeyStoreException(-26)").
    fun nativeErrorCode(e: Throwable): String {
        if (e is LocalAuthError) return e.rawCode.toString()
        val rawPromptCode = (e as? SecurityException)?.cause?.message
        if (rawPromptCode?.toIntOrNull() != null) return rawPromptCode
        val root = if (e is LocalKeyNotAuthorizedException) e.cause ?: e else e
        val keystoreCode = generateSequence(root) { it.cause }
            .mapNotNull { t -> t.message?.let { keystoreCodeRegex.find(it)?.groupValues?.get(1) } }
            .firstOrNull()
        val name = root.javaClass.simpleName
        return if (keystoreCode != null) "$name($keystoreCode)" else name
    }

    // Non-matching attempts the prompt saw before it ended with this error; null when the error
    // didn't come from a prompt (e.g. the key was missing before any prompt was shown).
    fun failedAttempts(e: Throwable): Int? = (e as? LocalAuthError)?.failedAttempts

    // Classifies an exception thrown by the crypto operation that runs *after* a successful
    // prompt (Signature.sign(), Cipher.doFinal()). "Key user not authenticated" there means the
    // prompt said success but the key wasn't unlocked, so it becomes LocalKeyNotAuthorizedException
    // instead of UNKNOWN. Pruned-operation errors are left alone so the caller's retry still runs,
    // and an invalidated key still maps to KEY_INVALIDATED.
    fun classifyPostPromptFailure(e: Exception): Exception {
        if (isPrunedOperationError(e)) return e
        for (t in generateSequence<Throwable>(e) { it.cause }) {
            if (t is KeyPermanentlyInvalidatedException) return e
            if (t is UserNotAuthenticatedException) return LocalKeyNotAuthorizedException(e)
            if (t.message?.contains("not authenticated", ignoreCase = true) == true) return LocalKeyNotAuthorizedException(e)
        }
        return e
    }

    fun biometricErrorName(code: Int): String {
        return when (code) {
            BiometricManager.BIOMETRIC_SUCCESS -> "SUCCESS"
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> "NOT_ENROLLED"
            BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE -> "NOT_SUPPORTED"
            BiometricManager.BIOMETRIC_ERROR_HW_UNAVAILABLE -> "NOT_AVAILABLE"
            BiometricManager.BIOMETRIC_ERROR_SECURITY_UPDATE_REQUIRED -> "SECURITY_UPDATE_REQUIRED"
            14 -> "ERROR_NO_DEVICE_CREDENTIAL" // BIOMETRIC_ERROR_NO_DEVICE_CREDENTIAL
            7 -> "lockedOut" // BIOMETRIC_ERROR_LOCKOUT
            9 -> "lockedOutPermanent" // BIOMETRIC_ERROR_LOCKOUT_PERMANENT
            else -> "UNKNOWN ($code)"
        }
    }

    fun mapBiometricManagerError(code: Int, strength: IdentityBiometricStrength): Pair<IdentityError, String> {
        return when (code) {
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> IdentityError.NOT_ENROLLED to "No biometrics enrolled"
            BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE -> IdentityError.NOT_SUPPORTED to "Biometric hardware not found"
            BiometricManager.BIOMETRIC_ERROR_HW_UNAVAILABLE -> IdentityError.NOT_AVAILABLE to "Biometric hardware unavailable"
            BiometricManager.BIOMETRIC_ERROR_SECURITY_UPDATE_REQUIRED -> IdentityError.SECURITY_UPDATE_REQUIRED to "Security update required"
            14 -> IdentityError.PASSCODE_NOT_SET to "No device lock configured"
            else -> IdentityError.NOT_AVAILABLE to "Biometric authentication not possible (code $code)"
        }
    }

    fun isPrunedOperationError(e: Throwable): Boolean {
        val msg = e.message ?: ""
        return msg.contains("INVALID_OPERATION_HANDLE") || msg.contains("Pruned")
    }
}
