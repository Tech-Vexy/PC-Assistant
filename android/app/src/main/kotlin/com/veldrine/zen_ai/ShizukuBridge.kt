package com.veldrine.zen_ai

import android.content.Context
import android.content.pm.PackageManager
import java.io.BufferedReader
import java.io.InputStreamReader
import java.util.concurrent.TimeUnit

/**
 * Reflection-backed Shizuku binder bridge (Tier 2 of the 3-Tier Action Waterfall).
 *
 * Uses runtime reflection against `rikka.shizuku.Shizuku` when bundled or exposed,
 * while probing `moe.shizuku.privileged.api` package state cleanly when Shizuku is
 * absent so builds succeed without third-party Maven repository dependencies.
 */
object ShizukuBridge {
    private const val SHIZUKU_MANAGER_PKG = "moe.shizuku.privileged.api"
    private const val SHIZUKU_CLASS = "rikka.shizuku.Shizuku"

    private val blockedShellPatterns = listOf(
        "rm -rf /",
        "rm -rf /*",
        "mkfs",
        "dd if=",
        "reboot",
        "recovery",
        "wipe",
        "locksettings"
    )

    fun isManagerInstalled(context: Context): Boolean {
        return try {
            context.packageManager.getPackageInfo(SHIZUKU_MANAGER_PKG, 0)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun getStatus(context: Context): Map<String, Any> {
        val installed = isManagerInstalled(context)
        return try {
            val clazz = Class.forName(SHIZUKU_CLASS)
            val pingBinder = clazz.getMethod("pingBinder").invoke(null) as? Boolean ?: false
            if (!pingBinder) {
                return mapOf(
                    "status" to "binder_dead",
                    "installed" to installed,
                    "binder_alive" to false,
                    "authorized" to false
                )
            }
            val permResult = clazz.getMethod("checkSelfPermission").invoke(null) as? Int
                ?: PackageManager.PERMISSION_DENIED
            val authorized = permResult == PackageManager.PERMISSION_GRANTED
            val uid = (clazz.getMethod("getUid").invoke(null) as? Int) ?: -1
            val version = (clazz.getMethod("getVersion").invoke(null) as? Int) ?: -1
            mapOf(
                "status" to if (authorized) "ready" else "permission_required",
                "installed" to true,
                "binder_alive" to true,
                "authorized" to authorized,
                "uid" to uid,
                "version" to version
            )
        } catch (_: ClassNotFoundException) {
            mapOf(
                "status" to if (installed) "sdk_bridge_inactive" else "not_installed",
                "installed" to installed,
                "binder_alive" to false,
                "authorized" to false
            )
        } catch (e: Exception) {
            mapOf(
                "status" to "error",
                "installed" to installed,
                "binder_alive" to false,
                "authorized" to false,
                "error" to (e.message ?: "Shizuku probe error")
            )
        }
    }

    fun requestPermission(requestCode: Int = 4092): Boolean {
        return try {
            val clazz = Class.forName(SHIZUKU_CLASS)
            val ping = clazz.getMethod("pingBinder").invoke(null) as? Boolean ?: false
            if (!ping) return false
            val perm = clazz.getMethod("checkSelfPermission").invoke(null) as? Int
                ?: PackageManager.PERMISSION_DENIED
            if (perm == PackageManager.PERMISSION_GRANTED) return true
            clazz.getMethod("requestPermission", Int::class.javaPrimitiveType)
                .invoke(null, requestCode)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun executeCommand(
        context: Context,
        command: String,
        timeoutSec: Long = 10L
    ): Map<String, Any?> {
        val trimmed = command.trim()
        if (trimmed.isEmpty()) {
            return mapOf("status" to "error", "error" to "Command cannot be empty.")
        }
        val lower = trimmed.lowercase()
        if (blockedShellPatterns.any { lower.contains(it) }) {
            return mapOf(
                "status" to "blocked",
                "error" to "Destructive or credential-altering shell command blocked by policy."
            )
        }

        val status = getStatus(context)
        if (status["authorized"] != true) {
            return mapOf(
                "status" to "unauthorized",
                "shizuku_status" to status["status"],
                "installed" to status["installed"],
                "error" to "Shizuku ADB/UserService is not active or authorized."
            )
        }

        return try {
            val clazz = Class.forName(SHIZUKU_CLASS)
            val newProcessMethod = clazz.getDeclaredMethod(
                "newProcess",
                Array<String>::class.java,
                Array<String>::class.java,
                String::class.java
            ).apply {
                isAccessible = true
            }

            val proc = newProcessMethod.invoke(
                null,
                arrayOf("sh", "-c", trimmed),
                null,
                null
            ) as Process

            val finished = proc.waitFor(timeoutSec, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                return mapOf(
                    "status" to "timeout",
                    "error" to "Shizuku command timed out after ${timeoutSec}s."
                )
            }

            val stdout = BufferedReader(InputStreamReader(proc.inputStream)).use { it.readText() }
            val stderr = BufferedReader(InputStreamReader(proc.errorStream)).use { it.readText() }
            val exitCode = proc.exitValue()

            mapOf(
                "status" to if (exitCode == 0) "done" else "error",
                "tier" to "shizuku_userservice",
                "exit_code" to exitCode,
                "stdout" to stdout.trim(),
                "stderr" to stderr.trim()
            )
        } catch (e: Exception) {
            mapOf(
                "status" to "error",
                "error" to (e.message ?: "Shizuku execution failed")
            )
        }
    }

    fun toggleSystemSetting(
        context: Context,
        setting: String,
        enabled: Boolean
    ): Map<String, Any?> {
        val stateWord = if (enabled) "enable" else "disable"
        val shellCmd = when (setting.lowercase().trim()) {
            "wifi", "wi-fi" -> "svc wifi $stateWord"
            "mobile_data", "data", "cellular" -> "svc data $stateWord"
            "bluetooth", "bt" -> "cmd bluetooth_manager $stateWord"
            "nfc" -> "svc nfc $stateWord"
            "airplane", "airplane_mode" -> "cmd connectivity airplane-mode $stateWord"
            "notifications_panel", "statusbar" ->
                if (enabled) "cmd statusbar expand-notifications" else "cmd statusbar collapse"
            "quick_settings" ->
                if (enabled) "cmd statusbar expand-settings" else "cmd statusbar collapse"
            else -> return mapOf(
                "status" to "unsupported_setting",
                "error" to "Unsupported Shizuku toggle setting: $setting"
            )
        }
        return executeCommand(context, shellCmd)
    }
}
