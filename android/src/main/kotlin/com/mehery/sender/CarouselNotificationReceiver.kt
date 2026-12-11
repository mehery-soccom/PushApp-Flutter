package com.mehery.sender

import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.os.Build
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import java.net.HttpURLConnection
import java.net.URL
import kotlin.math.min

data class CarouselCtaButton(
    val id: String,
    val title: String,
    val url: String?,
)

class CarouselNotificationReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            ACTION_AUTO -> advance(context, intent.getIntExtra(EXTRA_ID, -1))
            ACTION_STOP_AUTO -> stop(context, intent.getIntExtra(EXTRA_ID, -1))
            else -> clearLegacyState(context)
        }
    }

    companion object {
        private const val TAG = "MeSendCarousel"
        private const val LEGACY_PREF_NAME = "mesend_carousel_notification_prefs"
        private const val AUTO_REQUEST_CODE = 9100
        private const val EXTRA_ID = "carousel_id"
        private const val STEP_MS = 3_000L

        const val ACTION_AUTO = "com.mehery.sender.ACTION_CAROUSEL_AUTO"
        const val ACTION_STOP_AUTO = "com.mehery.sender.ACTION_CAROUSEL_STOP_AUTO"

        private data class Running(
            val campaign: Campaign,
            val notificationId: Int,
            val postedAt: Long,
            val index: Int,
        )

        private data class Campaign(
            val title: String,
            val body: String,
            val clickToken: String?,
            val images: List<String>,
            val index: Int,
            val clickUrl: String?,
            val buttons: List<CarouselCtaButton>,
            val channelId: String,
        )

        private val running = mutableMapOf<Int, Running>()

        @Volatile
        private var pending: Campaign? = null

        @Synchronized
        fun storeCarouselState(
            context: Context,
            title: String,
            body: String,
            clickToken: String?,
            images: List<String>,
            index: Int = 0,
            clickUrl: String? = null,
            ctaButtons: List<CarouselCtaButton> = emptyList(),
            channelId: String = DEFAULT_CHANNEL_ID,
        ) {
            clearLegacyState(context)
            val valid = images.filter { it.isNotBlank() }
            pending = if (valid.isEmpty()) {
                null
            } else {
                Campaign(
                    title,
                    body,
                    clickToken,
                    valid,
                    index.coerceIn(0, valid.lastIndex),
                    clickUrl,
                    ctaButtons.take(3),
                    channelId,
                )
            }
        }

        @Synchronized
        fun showInitial(context: Context) {
            val campaign = pending
            pending = null
            if (campaign == null) {
                Log.w(TAG, "showInitial without a new campaign")
                return
            }
            val notificationId = (System.currentTimeMillis() and 0x7fffffffL).toInt()
            val item = Running(
                campaign,
                notificationId,
                System.currentTimeMillis(),
                campaign.index,
            )
            synchronized(running) { running[notificationId] = item }
            Log.i(TAG, "Showing carousel token=${campaign.clickToken} id=$notificationId")
            post(context.applicationContext, item, scheduleNext = campaign.images.size > 1)
        }

        private fun advance(context: Context, notificationId: Int) {
            val item = synchronized(running) { running[notificationId] }
            if (item == null || !isPosted(context, notificationId)) {
                stop(context, notificationId)
                return
            }
            val next = Running(
                item.campaign,
                item.notificationId,
                item.postedAt,
                (item.index + 1) % item.campaign.images.size,
            )
            synchronized(running) { running[notificationId] = next }
            post(context.applicationContext, next, scheduleNext = true)
        }

        private fun stop(context: Context, notificationId: Int) {
            synchronized(running) { running.remove(notificationId) }
            cancelStep(context, notificationId)
        }

        private fun isPosted(context: Context, notificationId: Int): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
            val manager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            return manager.activeNotifications.any { it.id == notificationId }
        }

        fun stopRepeats(context: Context) {
            val prefs = context.getSharedPreferences(LEGACY_PREF_NAME, Context.MODE_PRIVATE)
            val alreadyCleared = prefs.getBoolean("repeats_cleared", false)
            clearLegacyState(context)
            if (!alreadyCleared) {
                prefs.edit().putBoolean("repeats_cleared", true).apply()
            }
        }

        private fun clearLegacyState(context: Context) {
            context.getSharedPreferences(LEGACY_PREF_NAME, Context.MODE_PRIVATE)
                .edit().clear().apply()
            val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val alarm = PendingIntent.getBroadcast(
                context,
                AUTO_REQUEST_CODE,
                Intent(context, CarouselNotificationReceiver::class.java).apply {
                    action = ACTION_AUTO
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            alarmManager.cancel(alarm)
        }

        private fun ensureChannel(context: Context, channelId: String) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(channelId) != null) return
            val channel = NotificationChannel(
                channelId,
                "Push notifications",
                NotificationManager.IMPORTANCE_HIGH,
            )
            manager.createNotificationChannel(channel)
        }

        private fun post(context: Context, item: Running, scheduleNext: Boolean) {
            Thread {
                val campaign = item.campaign
                val notificationId = item.notificationId
                ensureChannel(context, campaign.channelId)
                val rawBitmap = downloadBitmap(campaign.images[item.index])

                val openIntent = Intent(context, CTATrackingActivity::class.java).apply {
                    putExtra("click_token", campaign.clickToken)
                    putExtra("notification_id", notificationId)
                    putExtra(
                        LiveActivityMessagingService.EXTRA_TRACK_EVENT,
                        LiveActivityMessagingService.TRACK_EVENT_OPEN,
                    )
                    putExtra("cta_url", campaign.clickUrl)
                }
                val builder = NotificationCompat.Builder(context, campaign.channelId)
                    .setSmallIcon(R.drawable.ic_notification)
                    .setContentTitle(campaign.title)
                    .setContentText(campaign.body)
                    .setWhen(item.postedAt)
                    .setShowWhen(true)
                    .setPriority(NotificationCompat.PRIORITY_HIGH)
                    .setAutoCancel(true)
                    .setOnlyAlertOnce(true)
                    .setDeleteIntent(stepIntent(context, notificationId, ACTION_STOP_AUTO))
                    .setContentIntent(
                        PendingIntent.getActivity(
                            context,
                            notificationId,
                            openIntent,
                            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                        ),
                    )

                for ((i, button) in campaign.buttons.withIndex()) {
                    val ctaIntent = Intent(context, CTATrackingActivity::class.java).apply {
                        putExtra("click_token", campaign.clickToken)
                        putExtra("notification_id", notificationId)
                        putExtra(
                            LiveActivityMessagingService.EXTRA_TRACK_EVENT,
                            LiveActivityMessagingService.TRACK_EVENT_CTA,
                        )
                        putExtra("cta_id", button.title)
                        putExtra("button_id", button.title)
                        putExtra("cta_url", button.url)
                    }
                    builder.addAction(
                        0,
                        button.title,
                        PendingIntent.getActivity(
                            context,
                            notificationId + 1 + i,
                            ctaIntent,
                            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                        ),
                    )
                }

                if (rawBitmap != null) {
                    val picture = withPageDots(
                        context,
                        rawBitmap,
                        item.index,
                        campaign.images.size,
                    )
                    builder.setLargeIcon(picture)
                    builder.setStyle(
                        NotificationCompat.BigPictureStyle()
                            .bigPicture(picture)
                            .bigLargeIcon(null as Bitmap?),
                    )
                } else {
                    builder.setStyle(NotificationCompat.BigTextStyle().bigText(campaign.body))
                }

                val manager =
                    context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                manager.notify(notificationId, builder.build())
                if (scheduleNext && campaign.images.size > 1) {
                    scheduleStep(context, notificationId)
                }
            }.start()
        }

        private fun scheduleStep(context: Context, notificationId: Int) {
            val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val triggerAt = SystemClock.elapsedRealtime() + STEP_MS
            val pending = stepIntent(context, notificationId, ACTION_AUTO)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    alarmManager.setExactAndAllowWhileIdle(
                        AlarmManager.ELAPSED_REALTIME_WAKEUP,
                        triggerAt,
                        pending,
                    )
                } else {
                    alarmManager.setExact(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pending)
                }
            } catch (_: SecurityException) {
                alarmManager.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pending)
            }
        }

        private fun cancelStep(context: Context, notificationId: Int) {
            val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            alarmManager.cancel(stepIntent(context, notificationId, ACTION_AUTO))
        }

        private fun stepIntent(
            context: Context,
            notificationId: Int,
            action: String,
        ): PendingIntent {
            return PendingIntent.getBroadcast(
                context,
                notificationId,
                Intent(context, CarouselNotificationReceiver::class.java).apply {
                    this.action = action
                    putExtra(EXTRA_ID, notificationId)
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        private fun withPageDots(
            context: Context,
            source: Bitmap,
            index: Int,
            total: Int,
        ): Bitmap {
            val base = cropToBanner(source)
            if (total <= 1) return base
            val canvas = Canvas(base)
            // dp-based so dots look the same for 2- and 3-image carousels on all densities.
            val density = context.resources.displayMetrics.density
            val radius = 2f * density
            val gap = 7f * density
            val cy = base.height * 0.80f
            val start = (base.width - (total - 1) * gap) / 2f
            val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
            for (i in 0 until total) {
                fill.color = if (i == index) Color.WHITE else Color.argb(210, 90, 90, 90)
                canvas.drawCircle(start + i * gap, cy, radius, fill)
            }
            return base
        }

        private fun cropToBanner(source: Bitmap): Bitmap {
            val targetHeight = min(source.height, source.width / 2)
            val targetWidth = min(source.width, source.height * 2)
            if (targetWidth <= 0 || targetHeight <= 0) {
                return source.copy(Bitmap.Config.ARGB_8888, true) ?: source
            }
            val cropped = Bitmap.createBitmap(
                source,
                (source.width - targetWidth) / 2,
                (source.height - targetHeight) / 2,
                targetWidth,
                targetHeight,
            )
            return cropped.copy(Bitmap.Config.ARGB_8888, true) ?: cropped
        }

        private fun downloadBitmap(urlString: String): Bitmap? {
            return try {
                val connection = URL(urlString).openConnection() as HttpURLConnection
                connection.instanceFollowRedirects = true
                connection.setRequestProperty("Accept", "image/*")
                connection.setRequestProperty(
                    "User-Agent",
                    "Mozilla/5.0 (Android) AppleWebKit/537.36 (KHTML, like Gecko) Chrome Mobile Safari/537.36",
                )
                connection.connectTimeout = 12000
                connection.readTimeout = 12000
                if (connection.responseCode != HttpURLConnection.HTTP_OK) {
                    Log.w(TAG, "Image HTTP ${connection.responseCode} for $urlString")
                    return null
                }
                connection.inputStream.use { BitmapFactory.decodeStream(it) }
            } catch (e: Exception) {
                Log.e(TAG, "Image download failed for $urlString", e)
                null
            }
        }

        const val DEFAULT_CHANNEL_ID = "mesend_carousel_channel"
    }
}