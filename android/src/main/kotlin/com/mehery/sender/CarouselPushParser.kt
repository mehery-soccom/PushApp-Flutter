package com.mehery.sender

import org.json.JSONArray
import java.net.URLDecoder

/** Parses Mehery FCM data fields for native carousel tray notifications. */
object CarouselPushParser {

    fun parseCarouselImages(data: Map<String, String>): List<String> {
        val directJson = data["images"]
        if (!directJson.isNullOrBlank()) {
            val parsed = parseArrayLikeString(directJson)
            if (parsed.isNotEmpty()) return parsed
            if (looksLikeUrl(directJson)) return listOf(directJson)
        }

        val keyCandidates = listOf(
            "images",
            "image_urls",
            "imageUrls",
            "imageUrl",
            "image_url",
            "image",
            "carousel_images",
            "carouselImages",
        )
        val urls = keyCandidates
            .mapNotNull { key -> data[key] }
            .flatMap { value ->
                val parsed = parseArrayLikeString(value)
                if (parsed.isNotEmpty()) parsed else listOf(value)
            }
            .map { it.trim() }
            .filter { looksLikeUrl(it) }
            .distinct()

        if (urls.isNotEmpty()) return urls

        return data
            .filterKeys { key ->
                Regex("^image\\d+$", RegexOption.IGNORE_CASE).matches(key) ||
                    Regex("^image_\\d+$", RegexOption.IGNORE_CASE).matches(key)
            }
            .values
            .map { it.trim() }
            .filter { looksLikeUrl(it) }
            .distinct()
    }

    fun parseCarouselCtaButtons(data: Map<String, String>): List<CarouselCtaButton> {
        val buttons = mutableListOf<CarouselCtaButton>()
        for (i in 1..3) {
            val title = data["title$i"]?.trim().orEmpty()
            if (title.isEmpty()) continue
            val id = firstNonBlank(
                data["action$i"],
                data["button_id$i"],
                data["buttonId$i"],
            ).ifEmpty { "action$i" }
            val url = data["url$i"]?.trim()?.takeIf { it.isNotEmpty() }
            buttons.add(CarouselCtaButton(id = id, title = title, url = url))
        }
        return buttons
    }

    fun resolveNotificationOpenUrl(data: Map<String, String>): String? {
        val keys = listOf(
            "notification_url",
            "notificationUrl",
            "deeplink",
            "deep_link",
            "deepLink",
            "click_url",
            "clickUrl",
            "landing_url",
            "landingUrl",
            "link",
            "url",
        )
        for (key in keys) {
            val value = data[key]?.trim().orEmpty()
            if (value.isEmpty()) continue
            if (value.contains("://") || value.startsWith("/")) return value
        }
        return null
    }

    private fun parseArrayLikeString(raw: String): List<String> {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return emptyList()

        val normalized = decodeAndNormalizeRawValue(trimmed)

        if (normalized.startsWith("[") && normalized.endsWith("]")) {
            try {
                val array = JSONArray(normalized)
                return buildList {
                    for (i in 0 until array.length()) {
                        val value = decodeAndNormalizeRawValue(array.optString(i)).trim()
                        if (looksLikeUrl(value)) add(value)
                    }
                }
            } catch (_: Exception) {
                // Fall through.
            }
        }

        if (
            normalized.contains(",") ||
            normalized.contains("|") ||
            normalized.contains(";")
        ) {
            return normalized
                .split(",", "|", ";")
                .map { decodeAndNormalizeRawValue(it).trim() }
                .filter { looksLikeUrl(it) }
        }
        return if (looksLikeUrl(normalized)) listOf(normalized) else emptyList()
    }

    private fun decodeAndNormalizeRawValue(raw: String): String {
        var value = raw.trim()
        repeat(3) {
            if (
                (value.startsWith("\"") && value.endsWith("\"")) ||
                (value.startsWith("'") && value.endsWith("'"))
            ) {
                value = value.substring(1, value.length - 1).trim()
            }
        }
        return try {
            URLDecoder.decode(value, Charsets.UTF_8.name())
        } catch (_: Exception) {
            value
        }
    }

    private fun looksLikeUrl(value: String): Boolean {
        val v = value.trim()
        return v.startsWith("http://", ignoreCase = true) ||
            v.startsWith("https://", ignoreCase = true)
    }

    private fun firstNonBlank(vararg values: String?): String {
        for (value in values) {
            val trimmed = value?.trim().orEmpty()
            if (trimmed.isNotEmpty()) return trimmed
        }
        return ""
    }
}