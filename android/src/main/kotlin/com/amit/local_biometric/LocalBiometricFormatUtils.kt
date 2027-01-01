package com.amit.local_biometric

import android.util.Base64

object LocalBiometricFormatUtils {

    data class FormattedOutput(val value: String)

    fun formatOutput(data: ByteArray, format: IdentityKeyFormat): FormattedOutput {
        return when (format) {
            IdentityKeyFormat.BASE64, IdentityKeyFormat.RAW -> FormattedOutput(Base64.encodeToString(data, Base64.NO_WRAP))
            IdentityKeyFormat.PEM -> {
                val base64 = Base64.encodeToString(data, Base64.NO_WRAP)
                val pem = "-----BEGIN PUBLIC KEY-----\n" +
                        base64.chunked(64).joinToString("\n") +
                        "\n-----END PUBLIC KEY-----"
                FormattedOutput(pem)
            }
            IdentityKeyFormat.HEX -> FormattedOutput(bytesToHex(data))
        }
    }

    fun parsePayload(payload: String, format: IdentityPayloadFormat): ByteArray {
        return when (format) {
            IdentityPayloadFormat.BASE64 -> Base64.decode(payload, Base64.DEFAULT)
            IdentityPayloadFormat.HEX -> hexToBytes(payload)
            IdentityPayloadFormat.RAW -> Base64.decode(payload, Base64.DEFAULT)
        }
    }

    fun bytesToHex(bytes: ByteArray): String {
        val hexChars = CharArray(bytes.size * 2)
        val hexArray = "0123456789abcdef".toCharArray()
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            hexChars[i * 2] = hexArray[v ushr 4]
            hexChars[i * 2 + 1] = hexArray[v and 0x0F]
        }
        return String(hexChars)
    }

    // Strict: pairs of ASCII hex digits, no separators. Anything else is invalidInput
    // (IllegalArgumentException), not an IndexOutOfBounds crash or silently wrong bytes.
    private fun hexToBytes(hex: String): ByteArray {
        require(hex.length % 2 == 0) { "Hex payload must have an even number of digits" }
        val data = ByteArray(hex.length / 2)
        for (i in data.indices) {
            val hi = Character.digit(hex[i * 2], 16)
            val lo = Character.digit(hex[i * 2 + 1], 16)
            require(hi >= 0 && lo >= 0 && hex[i * 2].code < 128 && hex[i * 2 + 1].code < 128) { "Payload is not valid hex" }
            data[i] = ((hi shl 4) + lo).toByte()
        }
        return data
    }
}
