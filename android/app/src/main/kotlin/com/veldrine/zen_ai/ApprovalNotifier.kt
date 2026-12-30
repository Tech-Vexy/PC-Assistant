package com.veldrine.zen_ai

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import java.net.HttpURLConnection
import java.net.URL
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

/**
 * Posts heads-up approval notifications with inline Approve/Deny actions so
 * remote tool approvals can be resolved while the app is backgrounded.
 *
 * Non-sensitive approvals resolve directly over HTTP from the service —
 * no Flutter engine required. Sensitive approvals only offer a "Review"
 * action that brings the app forward, where the biometric / device-
 * credential step-up in ApprovalRequestDialog still applies.
 */
object ApprovalNotifier {

    private const val CHANNEL_ID = "device_assistant_approvals"
    private const val NOTIF_ID_BASE = 3000

    /** Mirrors the bridge daemon's approval lifetime so stale
     *  notifications expire on their own. */
    private const val NOTIFICATION_TIMEOUT_MS = 130_000L

    /** Bridge backend credentials pushed once from Dart via
     *  `configureApprovalBackend`. Held in memory only — never persisted. */
    class Backend(
        val serverUrl: String,
        val authToken: String?,
        val signingSecret: String?,
    )

    @Volatile
    var backend: Backend? = null
        private set

    /** approvalId -> notification id, for diff/cancel bookkeeping. */
    private val postedIds = HashMap<String, Int>()
    private var nextNotifId = NOTIF_ID_BASE

    fun configure(
        context: Context,
        serverUrl: String?,
        authToken: String?,
        signingSecret: String?,
    ) {
        backend = if (serverUrl.isNullOrBlank()) {
            null
        } else {
            Backend(serverUrl, authToken, signingSecret)
        }
        createChannel(context)
    }

    /** Reconciles the visible approval notifications with [items]
     *  ({id, tool, args_preview, sensitive}). */
    fun showAll(context: Context, items: List<*>) {
        val manager = context.getSystemService(NotificationManager::class.java)
            ?: return
        if (!manager.areNotificationsEnabled()) return

        val parsed = items.mapNotNull { raw ->
            val map = raw as? Map<*, *> ?: return@mapNotNull null
            map["id"]?.toString()?.let { id ->
                mapOf(
                    "id" to id,
                    "tool" to (map["tool"]?.toString() ?: "remote action"),
                    "args_preview" to map["args_preview"]?.toString(),
                    "sensitive" to (map["sensitive"] == true),
                )
            }
        }
        val wanted = parsed.map { it["id"] as String }.toSet()

        // Cancel notifications whose approval is gone.
        val stale = postedIds.keys.filter { it !in wanted }
        for (id in stale) {
            postedIds.remove(id)?.let { manager.cancel(it) }
        }

        for (item in parsed) {
            val approvalId = item["id"] as String
            postOne(
                context,
                manager,
                approvalId,
                item["tool"] as String,
                item["args_preview"] as String?,
                item["sensitive"] as Boolean,
            )
        }
    }

    fun dismissAll(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java)
            ?: return
        for (notifId in postedIds.values) manager.cancel(notifId)
        postedIds.clear()
    }

    /** Called by AssistantForegroundService when an approval action fires. */
    fun handleDecision(context: Context, intent: Intent) {
        val approvalId = intent.getStringExtra(AssistantForegroundService.EXTRA_APPROVAL_ID)
            ?: return
        when (intent.getStringExtra(AssistantForegroundService.EXTRA_APPROVAL_DECISION)) {
            "approve", "deny" -> {
                val approved =
                    intent.getStringExtra(AssistantForegroundService.EXTRA_APPROVAL_DECISION) == "approve"
                resolveInBackground(context, approvalId, approved)
            }
            "review" -> openApp(context)
        }
    }

    // ── internals ──────────────────────────────────────────────────────────

    private fun notifIdFor(approvalId: String): Int {
        return postedIds.getOrPut(approvalId) {
            val id = nextNotifId
            nextNotifId += 3 // +1/-style action requestCodes stay unique
            id
        }
    }

    private fun actionIntent(
        context: Context,
        requestCode: Int,
        approvalId: String,
        decision: String,
    ): PendingIntent {
        val intent = Intent(context, AssistantForegroundService::class.java).apply {
            action = AssistantForegroundService.ACTION_APPROVAL_DECISION
            putExtra(AssistantForegroundService.EXTRA_APPROVAL_ID, approvalId)
            putExtra(AssistantForegroundService.EXTRA_APPROVAL_DECISION, decision)
        }
        return PendingIntent.getService(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun openAppIntent(context: Context): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            context,
            0,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun postOne(
        context: Context,
        manager: NotificationManager,
        approvalId: String,
        tool: String,
        argsPreview: String?,
        sensitive: Boolean,
    ) {
        val notifId = notifIdFor(approvalId)
        val contentText = argsPreview?.take(140) ?: "Tap to review"

        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(
                if (sensitive) android.R.drawable.ic_lock_lock
                else android.R.drawable.ic_dialog_alert
            )
            .setContentTitle("Approval required: $tool")
            .setContentText(contentText)
            .setStyle(NotificationCompat.BigTextStyle().bigText(argsPreview ?: tool))
            .setContentIntent(openAppIntent(context))
            .setAutoCancel(true)
            .apply {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    setTimeoutAfter(NOTIFICATION_TIMEOUT_MS)
                }
            }
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_REMINDER)

        if (sensitive) {
            // Never approve sensitive actions from the shade — the
            // biometric / PIN step-up only exists inside the app.
            builder.addAction(
                android.R.drawable.ic_menu_view,
                "Review in app",
                actionIntent(context, notifId + 1, approvalId, "review"),
            )
        } else {
            builder
                .addAction(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "Deny",
                    actionIntent(context, notifId + 1, approvalId, "deny"),
                )
                .addAction(
                    android.R.drawable.ic_menu_save,
                    "Approve",
                    actionIntent(context, notifId + 2, approvalId, "approve"),
                )
        }

        try {
            manager.notify(notifId, builder.build())
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS not granted — popup path still works.
        }
    }

    private fun openApp(context: Context) {
        try {
            openAppIntent(context).send()
        } catch (_: Exception) {
            // Background activity starts are restricted without the overlay
            // permission — the notification itself remains tappable.
        }
    }

    private fun resolveInBackground(
        context: Context,
        approvalId: String,
        approved: Boolean,
    ) {
        val b = backend ?: return
        thread {
            try {
                val body = """{"approved":$approved,"note":"via Device Assistant notification"}"""
                val ts = System.currentTimeMillis().toString()
                val url = URL("${b.serverUrl}/api/approvals/$approvalId/decision")
                val conn = url.openConnection() as HttpURLConnection
                conn.requestMethod = "POST"
                conn.connectTimeout = 5000
                conn.readTimeout = 5000
                conn.doOutput = true
                conn.setRequestProperty("Content-Type", "application/json")
                conn.setRequestProperty("X-Requested-With", "pc-assistant-agent")
                if (!b.authToken.isNullOrEmpty()) {
                    conn.setRequestProperty("X-Zen-Auth-Token", b.authToken)
                }
                if (!b.signingSecret.isNullOrEmpty()) {
                    conn.setRequestProperty("X-Zen-Timestamp", ts)
                    conn.setRequestProperty(
                        "X-Zen-Signature",
                        hmacSha256Hex(b.signingSecret, "$ts.$body"),
                    )
                }
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                val code = conn.responseCode
                conn.disconnect()
                if (code == 200) {
                    postedIds.remove(approvalId)?.let {
                        context.getSystemService(NotificationManager::class.java)
                            ?.cancel(it)
                    }
                    // Let Flutter drop the item immediately instead of
                    // waiting for the next approvals poll.
                    AssistantForegroundService.methodChannel?.invokeMethod(
                        "onApprovalResolved",
                        mapOf("id" to approvalId, "approved" to approved),
                    )
                }
            } catch (_: Exception) {
                // Leave the notification up — the bridge will time the
                // approval out on its own.
            }
        }
    }

    private fun hmacSha256Hex(secret: String, payload: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        return mac.doFinal(payload.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
    }

    private fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Approval Requests",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Human-in-the-loop approvals for remote actions"
                setShowBadge(true)
            }
            context.getSystemService(NotificationManager::class.java)
                ?.createNotificationChannel(channel)
        }
    }
}
