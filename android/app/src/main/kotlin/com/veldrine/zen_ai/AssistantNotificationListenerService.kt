package com.veldrine.zen_ai

import android.app.Notification
import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationManagerCompat
import java.util.concurrent.ConcurrentHashMap

data class CachedNotification(
    val key: String,
    val id: Int,
    val tag: String? = null,
    val packageName: String,
    val title: String,
    val text: String,
    val subText: String,
    val timestamp: Long,
    val canReply: Boolean,
    val otpRedacted: Boolean = false
)

class AssistantNotificationListenerService : NotificationListenerService() {

    companion object {
        var instance: AssistantNotificationListenerService? = null
            private set

        private val cachedNotifications = ConcurrentHashMap<String, CachedNotification>()
        private val replyActions = ConcurrentHashMap<String, Pair<Notification.Action, RemoteInput>>()
        private val otpKeywordRegex = Regex(
            "(?i)\\b(otp|verification|passcode|security code|one-time|2fa|auth code|login code)\\b"
        )
        private val otpDigitsRegex = Regex("\\b\\d{4,8}\\b")

        /**
         * Scrubs 4-8 digit OTP / verification tokens so 2FA secrets never leak
         * into LLM prompts or AgentThoughtBus streams.
         */
        fun scrubOtpIfPresent(raw: String): Pair<String, Boolean> {
            if (raw.isBlank() || !otpKeywordRegex.containsMatchIn(raw)) {
                return Pair(raw, false)
            }
            if (!otpDigitsRegex.containsMatchIn(raw)) {
                return Pair(raw, false)
            }
            return Pair(otpDigitsRegex.replace(raw, "[REDACTED_OTP]"), true)
        }

        fun isEnabled(context: Context): Boolean {
            val enabledListeners = NotificationManagerCompat.getEnabledListenerPackages(context)
            return enabledListeners.contains(context.packageName)
        }

        fun openSettings(context: Context) {
            val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            context.startActivity(intent)
        }

        fun getNotificationsList(): List<Map<String, Any?>> {
            return cachedNotifications.values
                .filter { !AssistantAccessibilityService.isPackageProtectedStatic(it.packageName) }
                .sortedByDescending { it.timestamp }
                .map {
                    mapOf(
                        "key" to it.key,
                        "id" to it.id,
                        "packageName" to it.packageName,
                        "title" to it.title,
                        "text" to it.text,
                        "subText" to it.subText,
                        "timestamp" to it.timestamp,
                        "canReply" to it.canReply,
                        "otpRedacted" to it.otpRedacted
                    )
                }
        }

        fun reply(context: Context, key: String, replyText: String): Boolean {
            val pair = replyActions[key] ?: return false
            val action = pair.first
            val remoteInput = pair.second

            return try {
                val intent = Intent()
                val bundle = Bundle()
                bundle.putCharSequence(remoteInput.resultKey, replyText)
                RemoteInput.addResultsToIntent(arrayOf(remoteInput), intent, bundle)
                action.actionIntent.send(context, 0, intent)
                true
            } catch (e: Exception) {
                false
            }
        }

        /**
         * Dismisses a posted notification by its StatusBarNotification key.
         * Returns false when the listener is disconnected or the key is stale.
         */
        fun dismissNotification(key: String): Boolean {
            val cached = cachedNotifications[key] ?: return false
            val service = instance ?: return false
            return try {
                service.cancelNotification(cached.packageName, cached.tag, cached.id)
                cachedNotifications.remove(key)
                replyActions.remove(key)
                true
            } catch (e: Exception) {
                false
            }
        }
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        instance = this
        syncActiveNotifications()
    }

    override fun onListenerDisconnected() {
        super.onListenerDisconnected()
        if (instance == this) {
            instance = null
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        if (instance == this) {
            instance = null
        }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        super.onNotificationPosted(sbn)
        if (sbn == null) return
        extractAndCacheNotification(sbn, broadcastToFlutter = true)
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        super.onNotificationRemoved(sbn)
        if (sbn == null) return
        cachedNotifications.remove(sbn.key)
        replyActions.remove(sbn.key)
    }

    private fun syncActiveNotifications() {
        try {
            val currentNotifications = activeNotifications ?: return
            currentNotifications.forEach { extractAndCacheNotification(it, broadcastToFlutter = false) }
        } catch (_: Exception) {}
    }

    private fun extractAndCacheNotification(
        sbn: StatusBarNotification,
        broadcastToFlutter: Boolean = false
    ) {
        val notification = sbn.notification ?: return
        val extras = notification.extras ?: return

        // Skip our own persistent foreground notification and SensitiveAppGuard packages
        if (sbn.packageName == packageName) return
        if (AssistantAccessibilityService.isPackageProtectedStatic(sbn.packageName)) {
            cachedNotifications.remove(sbn.key)
            replyActions.remove(sbn.key)
            return
        }

        val rawTitle = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: ""
        val rawText = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()
            ?: extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
            ?: ""
        val subText = extras.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString() ?: ""

        if (rawTitle.isBlank() && rawText.isBlank()) return

        val (title, titleRedacted) = scrubOtpIfPresent(rawTitle)
        val (text, textRedacted) = scrubOtpIfPresent(rawText)
        val otpRedacted = titleRedacted || textRedacted

        // Scan for inline RemoteInput reply action (e.g. WhatsApp, Slack, Signal, Messages, Telegram)
        var replyPair: Pair<Notification.Action, RemoteInput>? = null
        val actions = notification.actions
        if (actions != null) {
            for (action in actions) {
                val remoteInputs = action.remoteInputs
                if (remoteInputs != null && remoteInputs.isNotEmpty()) {
                    for (ri in remoteInputs) {
                        if (ri.allowFreeFormInput) {
                            replyPair = Pair(action, ri)
                            break
                        }
                    }
                }
                if (replyPair != null) break
            }
        }

        if (replyPair != null) {
            replyActions[sbn.key] = replyPair
        }

        val cached = CachedNotification(
            key = sbn.key,
            id = sbn.id,
            tag = sbn.tag,
            packageName = sbn.packageName,
            title = title,
            text = text,
            subText = subText,
            timestamp = sbn.postTime,
            canReply = replyPair != null,
            otpRedacted = otpRedacted
        )

        cachedNotifications[sbn.key] = cached

        if (broadcastToFlutter) {
            val dto = NotificationPostedDto(
                key = cached.key,
                id = cached.id.toLong(),
                packageName = cached.packageName,
                title = cached.title,
                text = cached.text,
                subText = cached.subText,
                timestamp = cached.timestamp,
                canReply = cached.canReply,
                otpRedacted = cached.otpRedacted
            )
            val payload = mapOf(
                "key" to cached.key,
                "id" to cached.id,
                "packageName" to cached.packageName,
                "title" to cached.title,
                "text" to cached.text,
                "subText" to cached.subText,
                "timestamp" to cached.timestamp,
                "canReply" to cached.canReply,
                "otpRedacted" to cached.otpRedacted
            )
            Handler(Looper.getMainLooper()).post {
                MainActivity.deviceEventsApi?.onNotificationPosted(dto)
                AssistantForegroundService.methodChannel?.invokeMethod(
                    "onNotificationPosted",
                    payload
                )
            }
        }
    }
}
