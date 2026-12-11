package com.mehery.sender

import android.content.Context

/** Cached push-track endpoint and identity for cold-start taps (before Flutter runs). */
object PushTrackNativeStore {
    private const val PREFS = "mesend_native_push_track"
    private const val KEY_TRACK_URL = "track_api_url"
    private const val KEY_USER_ID = "user_id"
    private const val KEY_DEVICE_ID = "device_id"
    private const val KEY_P_ID = "p_id"
    private const val KEY_APP_ID = "app_id"
    private const val KEY_APP_SECRET = "app_secret"

    private const val FLUTTER_PREFS = "FlutterSharedPreferences"

    data class Identity(
        val userId: String,
        val deviceId: String,
        val pId: String,
    )

    fun saveConfig(
        context: Context,
        trackApiUrl: String?,
        userId: String?,
        deviceId: String?,
        pId: String?,
        appId: String?,
        appSecret: String?,
    ) {
        val editor = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        trackApiUrl?.trim()?.takeIf { it.isNotEmpty() }?.let { editor.putString(KEY_TRACK_URL, it) }
        userId?.trim()?.let { editor.putString(KEY_USER_ID, it) }
        deviceId?.trim()?.let { editor.putString(KEY_DEVICE_ID, it) }
        pId?.trim()?.let { editor.putString(KEY_P_ID, it) }
        appId?.trim()?.let { editor.putString(KEY_APP_ID, it) }
        appSecret?.trim()?.let { editor.putString(KEY_APP_SECRET, it) }
        editor.apply()
    }

    fun resolveTrackUrl(context: Context): String? {
        val cached = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_TRACK_URL, null)
            ?.trim()
        if (!cached.isNullOrEmpty()) {
            return cached
        }
        return null
    }

    fun resolveAppCredentials(context: Context): Pair<String?, String?> {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        return prefs.getString(KEY_APP_ID, null) to prefs.getString(KEY_APP_SECRET, null)
    }

    fun resolveIdentity(context: Context): Identity {
        val native = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        var userId = native.getString(KEY_USER_ID, null)?.trim().orEmpty()
        var deviceId = native.getString(KEY_DEVICE_ID, null)?.trim().orEmpty()
        var pId = native.getString(KEY_P_ID, null)?.trim().orEmpty()

        if (userId.isEmpty() || deviceId.isEmpty()) {
            val flutter = context.getSharedPreferences(FLUTTER_PREFS, Context.MODE_PRIVATE)
            if (userId.isEmpty()) {
                userId = flutterString(flutter, "user_id")
                    ?: flutterString(flutter, "mesend_guest_user_id").orEmpty()
            }
            if (deviceId.isEmpty()) {
                deviceId = flutterString(flutter, "persistent_device_id").orEmpty()
            }
            if (pId.isEmpty()) {
                pId = flutterString(flutter, "mesend_p_id").orEmpty()
            }
        }
        return Identity(userId, deviceId, pId)
    }

    private fun flutterString(
        flutterPrefs: android.content.SharedPreferences,
        key: String,
    ): String? {
        return flutterPrefs.getString("flutter.$key", null)?.trim()?.takeIf { it.isNotEmpty() }
    }
}