package com.veldrine.zen_ai

import android.app.admin.DeviceAdminReceiver
import android.app.admin.DevicePolicyManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.Toast

/**
 * Least-Privilege Device Administrator Receiver enabling screen lock control,
 * failed-unlock intrusion detection (brute-force freeze), and encryption
 * posture verification without wipe-data or password-mutation privileges.
 */
class AssistantDeviceAdminReceiver : DeviceAdminReceiver() {

    companion object {
        private const val PREFS_NAME = "zen_device_admin_security"
        private const val KEY_FAILED_ATTEMPTS = "consecutive_failed_attempts"
        private const val KEY_UNLOCK_FROZEN = "assistant_unlock_frozen"
        private const val KEY_LAST_FAILED_MS = "last_failed_attempt_epoch_ms"
        private const val KEY_LAST_SUCCESS_MS = "last_manual_unlock_epoch_ms"
        private const val KEY_ASSISTANT_UNLOCK_ALLOWED = "assistant_unlock_allowed"

        const val MAX_FAILED_ATTEMPTS = 3

        data class AdminSecurityState(
            val failedAttempts: Int,
            val unlockFrozen: Boolean,
            val lastFailedEpochMs: Long,
            val lastManualUnlockEpochMs: Long,
            val assistantUnlockAllowed: Boolean
        )

        fun getComponentName(context: Context): ComponentName =
            ComponentName(context, AssistantDeviceAdminReceiver::class.java)

        fun getSecurityState(context: Context): AdminSecurityState {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val storedFailed = prefs.getInt(KEY_FAILED_ATTEMPTS, 0)
            val dpm = context.getSystemService(Context.DEVICE_POLICY_SERVICE) as? DevicePolicyManager
            val adminComp = getComponentName(context)
            val dpmFailed = try {
                if (dpm != null && dpm.isAdminActive(adminComp)) {
                    dpm.currentFailedPasswordAttempts
                } else {
                    0
                }
            } catch (_: Exception) {
                0
            }
            val effectiveFailed = maxOf(storedFailed, dpmFailed)
            val frozen = prefs.getBoolean(KEY_UNLOCK_FROZEN, false) ||
                effectiveFailed >= MAX_FAILED_ATTEMPTS
            return AdminSecurityState(
                failedAttempts = effectiveFailed,
                unlockFrozen = frozen,
                lastFailedEpochMs = prefs.getLong(KEY_LAST_FAILED_MS, 0L),
                lastManualUnlockEpochMs = prefs.getLong(KEY_LAST_SUCCESS_MS, 0L),
                assistantUnlockAllowed = prefs.getBoolean(KEY_ASSISTANT_UNLOCK_ALLOWED, true)
            )
        }

        fun isAssistantUnlockAllowed(context: Context): Boolean {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            return prefs.getBoolean(KEY_ASSISTANT_UNLOCK_ALLOWED, true)
        }

        fun setAssistantUnlockAllowed(context: Context, allowed: Boolean) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_ASSISTANT_UNLOCK_ALLOWED, allowed)
                .apply()
        }

        fun recordFailedAttempt(context: Context) {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val next = prefs.getInt(KEY_FAILED_ATTEMPTS, 0) + 1
            val freeze = next >= MAX_FAILED_ATTEMPTS
            prefs.edit()
                .putInt(KEY_FAILED_ATTEMPTS, next)
                .putBoolean(KEY_UNLOCK_FROZEN, freeze)
                .putLong(KEY_LAST_FAILED_MS, System.currentTimeMillis())
                .apply()
        }

        fun recordOwnerUnlockSuccess(context: Context) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putInt(KEY_FAILED_ATTEMPTS, 0)
                .putBoolean(KEY_UNLOCK_FROZEN, false)
                .putLong(KEY_LAST_SUCCESS_MS, System.currentTimeMillis())
                .apply()
        }
    }

    override fun onEnabled(context: Context, intent: Intent) {
        super.onEnabled(context, intent)
        Toast.makeText(
            context,
            "Zen Least-Privilege Security Guard Activated",
            Toast.LENGTH_SHORT
        ).show()
    }

    override fun onDisabled(context: Context, intent: Intent) {
        super.onDisabled(context, intent)
        Toast.makeText(
            context,
            "Zen Device Admin Privileges Deactivated",
            Toast.LENGTH_SHORT
        ).show()
    }

    override fun onPasswordFailed(context: Context, intent: Intent) {
        super.onPasswordFailed(context, intent)
        recordFailedAttempt(context)
    }

    override fun onPasswordSucceeded(context: Context, intent: Intent) {
        super.onPasswordSucceeded(context, intent)
        recordOwnerUnlockSuccess(context)
    }
}
