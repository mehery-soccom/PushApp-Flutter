package com.mehery.sender

import android.content.Context
import android.os.Build
import android.util.Log
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.nio.charset.StandardCharsets

/** Posts notification open/CTA track while Flutter is not running (cold start). */
object PushTrackNativeClient {
    private const val TAG = "PushTrackNative"

    fun postTrack(
        context: Context,
        token: String,
        event: String,
        ctaId: String? = null,
        buttonId: String? = null,
    ) {
        val normalizedToken = token.trim()
        val normalizedEvent = event.trim()
        if (normalizedToken.isEmpty() || normalizedEvent.isEmpty()) {
            return
        }
        val trackUrl = PushTrackNativeStore.resolveTrackUrl(context.applicationContext)
        if (trackUrl.isNullOrBlank()) {
            Log.w(TAG, "No track API URL cached — skip native cold-start track ($normalizedEvent)")
            return
        }
        Thread {
            try {
                val identity = PushTrackNativeStore.resolveIdentity(context.applicationContext)
                val body = JSONObject().apply {
                    put("t", normalizedToken)
                    put("event", normalizedEvent)
                    if (identity.userId.isNotEmpty()) {
                        put("user_id", identity.userId)
                    }
                    if (identity.deviceId.isNotEmpty()) {
                        put("device_id", identity.deviceId)
                    }
                    if (identity.userId.isNotEmpty() && identity.deviceId.isNotEmpty()) {
                        put("contact_id", "${identity.userId}_${identity.deviceId}")
                    }
                    if (identity.pId.isNotEmpty()) {
                        put("p_id", identity.pId)
                    }
                    if (normalizedEvent == "cta") {
                        put(
                            "data",
                            JSONObject().apply {
                                put("ctaId", (ctaId ?: "").trim())
                                put("button_id", (buttonId ?: ctaId ?: "").trim())
                            },
                        )
                    } else {
                        put("data", JSONObject())
                    }
                }
                val conn = URL(trackUrl).openConnection() as HttpURLConnection
                conn.requestMethod = "POST"
                conn.doOutput = true
                conn.connectTimeout = 15_000
                conn.readTimeout = 15_000
                conn.setRequestProperty("Content-Type", "application/json; charset=UTF-8")
                conn.setRequestProperty("X-OS-Name", "Android")
                conn.setRequestProperty("X-OS-Version", Build.VERSION.RELEASE ?: "")
                conn.setRequestProperty("X-API-Level", Build.VERSION.SDK_INT.toString())
                conn.setRequestProperty("X-Manufacturer", Build.MANUFACTURER ?: "")
                conn.setRequestProperty("X-Device-Model", Build.MODEL ?: "")
                conn.setRequestProperty("X-Bundle-ID", context.packageName)
                val (appId, appSecret) = PushTrackNativeStore.resolveAppCredentials(context)
                if (!appId.isNullOrBlank()) {
                    conn.setRequestProperty("X-App-Id", appId)
                }
                if (!appSecret.isNullOrBlank()) {
                    conn.setRequestProperty("X-App-Key", appSecret)
                }
                OutputStreamWriter(conn.outputStream, StandardCharsets.UTF_8).use {
                    it.write(body.toString())
                }
                val code = conn.responseCode
                Log.d(TAG, "Native push track [$normalizedEvent] HTTP $code")
                conn.disconnect()
            } catch (e: Exception) {
                Log.e(TAG, "Native push track failed: ${e.message}", e)
            }
        }.start()
    }
}