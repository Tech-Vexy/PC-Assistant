package com.veldrine.zen_ai

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import com.veldrine.zen_ai.controllers.AccessibilityBridgeController
import com.veldrine.zen_ai.controllers.DeviceOperationsBridgeController
import com.veldrine.zen_ai.controllers.TelephonyBridgeController
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class MainActivity : FlutterActivity() {
    companion object {
        var deviceEventsApi: DeviceEventsFlutterApi? = null
            private set
    }

    private val CHANNEL = "com.veldrine.zen_ai/bridge"
    private var methodChannel: MethodChannel? = null
    private var hotwordDetector: HotwordDetector? = null
    private var textToSpeech: TextToSpeech? = null
    private var isTtsInitialized: Boolean = false
    private val pendingTtsQueue: MutableList<String> = mutableListOf()
    private var pendingCredentialCallback: ((Boolean) -> Unit)? = null
    private val REQUEST_CONFIRM_CREDENTIAL = 4091
    private var telephonyController: TelephonyBridgeController? = null
    private var accessibilityController: AccessibilityBridgeController? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val eventsApi = DeviceEventsFlutterApi(flutterEngine.dartExecutor.binaryMessenger)
        deviceEventsApi = eventsApi

        telephonyController = TelephonyBridgeController(this)
        TelephonyHostApi.setUp(flutterEngine.dartExecutor.binaryMessenger, telephonyController)

        accessibilityController = AccessibilityBridgeController(this)
        AccessibilityHostApi.setUp(flutterEngine.dartExecutor.binaryMessenger, accessibilityController)

        val deviceOpsController = DeviceOperationsBridgeController(this)
        DeviceOperationsHostApi.setUp(flutterEngine.dartExecutor.binaryMessenger, deviceOpsController)

        hotwordDetector = HotwordDetector(
            context = this,
            onHotwordTriggered = { hotword, command ->
                runOnUiThread {
                    deviceEventsApi?.onHotwordDetected(HotwordEventDto(hotword = hotword, command = command))
                    methodChannel?.invokeMethod(
                        "onHotwordDetected",
                        mapOf("hotword" to hotword, "command" to command)
                    )
                }
            },
            onRmsChangedListener = { rms ->
                runOnUiThread {
                    deviceEventsApi?.onAudioRmsChanged(rms.toDouble())
                    methodChannel?.invokeMethod(
                        "onAudioRmsChanged",
                        mapOf("rms" to rms.toDouble())
                    )
                }
            },
            onPartialTranscriptListener = { partial ->
                runOnUiThread {
                    deviceEventsApi?.onPartialTranscript(partial)
                    methodChannel?.invokeMethod(
                        "onPartialTranscript",
                        mapOf("text" to partial)
                    )
                }
            }
        )

        initTextToSpeech()

        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAccessibilityEnabled" -> {
                        result.success(accessibilityController?.isAccessibilityEnabled() ?: false)
                    }

                    "openAccessibilitySettings" -> {
                        result.success(accessibilityController?.openAccessibilitySettings() ?: false)
                    }

                    "clickByText" -> {
                        val text = call.argument<String>("text") ?: ""
                        val viewId = call.argument<String>("viewId")
                        result.success(accessibilityController?.clickByText(text, viewId) ?: false)
                    }

                    "updateProtectedPackages" -> {
                        val packages = call.argument<List<String>>("packages") ?: emptyList()
                        accessibilityController?.updateProtectedPackages(packages)
                        result.success(true)
                    }

                    "injectTap" -> {
                        val x = call.argument<Double>("x") ?: 0.0
                        val y = call.argument<Double>("y") ?: 0.0
                        accessibilityController?.injectTap(TapRequest(x, y)) { res ->
                            runOnUiThread { result.success(res.getOrDefault(false)) }
                        } ?: result.success(false)
                    }

                    "injectSwipe" -> {
                        val startX = call.argument<Double>("startX") ?: 0.0
                        val startY = call.argument<Double>("startY") ?: 0.0
                        val endX = call.argument<Double>("endX") ?: 0.0
                        val endY = call.argument<Double>("endY") ?: 0.0
                        val duration = (call.argument<Int>("durationMs") ?: 300).toLong()
                        accessibilityController?.injectSwipe(SwipeRequest(startX, startY, endX, endY, duration)) { res ->
                            runOnUiThread { result.success(res.getOrDefault(false)) }
                        } ?: result.success(false)
                    }

                    "performNavigation" -> {
                        val action = (call.argument<Int>("action") ?: 1).toLong()
                        result.success(accessibilityController?.performNavigation(action) ?: false)
                    }

                    "dumpWindowHierarchy" -> {
                        val hierarchy = AssistantAccessibilityService.instance?.dumpWindowHierarchy() ?: emptyList<Map<String, Any>>()
                        result.success(hierarchy)
                    }

                    "getActivePackageName" -> {
                        val pkg = AssistantAccessibilityService.instance?.activePackageName
                        result.success(pkg)
                    }

                    "startForegroundService" -> {
                        val intent = Intent(this@MainActivity, AssistantForegroundService::class.java).apply {
                            action = AssistantForegroundService.ACTION_START
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    }

                    "stopForegroundService" -> {
                        val intent = Intent(this@MainActivity, AssistantForegroundService::class.java).apply {
                            action = AssistantForegroundService.ACTION_STOP
                        }
                        startService(intent)
                        result.success(true)
                    }

                    "canDrawOverlays" -> {
                        result.success(Settings.canDrawOverlays(this@MainActivity))
                    }

                    "openOverlayPermissionSettings" -> {
                        try {
                            val intent = Intent(
                                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:$packageName")
                            ).apply { flags = Intent.FLAG_ACTIVITY_NEW_TASK }
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            val fallback = Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION).apply {
                                flags = Intent.FLAG_ACTIVITY_NEW_TASK
                            }
                            startActivity(fallback)
                            result.success(true)
                        }
                    }

                    "setFloatingButton" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        val action = if (enabled) {
                            AssistantForegroundService.ACTION_SHOW_FLOATING_BUTTON
                        } else {
                            AssistantForegroundService.ACTION_HIDE_FLOATING_BUTTON
                        }
                        val intent = Intent(this@MainActivity, AssistantForegroundService::class.java).apply {
                            this.action = action
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    }

                    "isBatteryOptimizationIgnored" -> {
                        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
                        val isIgnored = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            powerManager.isIgnoringBatteryOptimizations(packageName)
                        } else {
                            true
                        }
                        result.success(isIgnored)
                    }

                    "requestIgnoreBatteryOptimization" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            try {
                                val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                                    data = Uri.parse("package:$packageName")
                                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                                }
                                startActivity(intent)
                                result.success(true)
                            } catch (e: Exception) {
                                val fallback = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS).apply {
                                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                                }
                                startActivity(fallback)
                                result.success(true)
                            }
                        } else {
                            result.success(true)
                        }
                    }

                    "minimizeApp" -> {
                        moveTaskToBack(true)
                        result.success(true)
                    }

                    "isNotificationPermissionGranted" -> {
                        val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == android.content.pm.PackageManager.PERMISSION_GRANTED
                        } else {
                            true
                        }
                        result.success(granted)
                    }

                    "requestNotificationPermission" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 101)
                        }
                        result.success(true)
                    }

                    "isMicrophonePermissionGranted" -> {
                        val granted = checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == android.content.pm.PackageManager.PERMISSION_GRANTED
                        result.success(granted)
                    }

                    "requestMicrophonePermission" -> {
                        requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 102)
                        result.success(true)
                    }

                    "launchApp" -> {
                        val target = call.argument<String>("packageName") ?: call.argument<String>("appName") ?: ""
                        val success = resolveAndLaunchApp(target)
                        result.success(success)
                    }

                    "launchSystemIntent" -> {
                        val action = call.argument<String>("action") ?: ""
                        val uriStr = call.argument<String>("uri")
                        val extras = call.argument<Map<String, Any>>("extras") ?: emptyMap()
                        val success = launchSystemIntent(action, uriStr, extras)
                        result.success(success)
                    }

                    "getInstalledApps" -> {
                        val apps = getInstalledAppsList()
                        result.success(apps)
                    }

                    "getContacts" -> {
                        val filter = call.argument<String>("query")
                        val contacts = queryDeviceContacts(filter)
                        result.success(contacts)
                    }

                    "isDeviceAdminActive" -> {
                        val dpm = getSystemService(Context.DEVICE_POLICY_SERVICE) as android.app.admin.DevicePolicyManager
                        val adminComponent = AssistantDeviceAdminReceiver.getComponentName(this@MainActivity)
                        result.success(dpm.isAdminActive(adminComponent))
                    }

                    "getDeviceAdminStatus" -> {
                        result.success(queryDeviceAdminSecurityStatus())
                    }

                    "isDeviceLocked" -> {
                        val km = getSystemService(Context.KEYGUARD_SERVICE) as? android.app.KeyguardManager
                        val locked = km != null && (km.isKeyguardLocked || km.isDeviceLocked)
                        result.success(locked)
                    }

                    "requestDeviceAdmin" -> {
                        val adminComponent = AssistantDeviceAdminReceiver.getComponentName(this@MainActivity)
                        val intent = Intent(android.app.admin.DevicePolicyManager.ACTION_ADD_DEVICE_ADMIN).apply {
                            putExtra(android.app.admin.DevicePolicyManager.EXTRA_DEVICE_ADMIN, adminComponent)
                            putExtra(
                                android.app.admin.DevicePolicyManager.EXTRA_ADD_EXPLANATION,
                                "Zen uses least-privilege Device Admin to lock the screen on command, " +
                                    "freeze assistant unlock after failed passcode attempts, and check storage encryption. " +
                                    "Zen never wipes data or modifies your PIN."
                            )
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        startActivity(intent)
                        result.success(true)
                    }

                    "revokeDeviceAdmin" -> {
                        val dpm = getSystemService(Context.DEVICE_POLICY_SERVICE) as android.app.admin.DevicePolicyManager
                        val adminComponent = AssistantDeviceAdminReceiver.getComponentName(this@MainActivity)
                        if (!dpm.isAdminActive(adminComponent)) {
                            result.success(mapOf("status" to "already_inactive", "is_device_admin_active" to false))
                        } else {
                            verifyOwnerBiometricOrCredential(
                                "Confirm your identity to deactivate Zen Security & Lock Guard"
                            ) { verified ->
                                if (verified) {
                                    try {
                                        dpm.removeActiveAdmin(adminComponent)
                                        result.success(mapOf("status" to "revoked", "is_device_admin_active" to false))
                                    } catch (e: Exception) {
                                        result.success(
                                            mapOf("status" to "error", "error" to (e.message ?: "Failed to revoke admin"))
                                        )
                                    }
                                } else {
                                    result.success(
                                        mapOf(
                                            "status" to "auth_required",
                                            "is_device_admin_active" to true,
                                            "error" to "Owner authentication required to revoke Device Administrator."
                                        )
                                    )
                                }
                            }
                        }
                    }

                    "setAssistantUnlockEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        verifyOwnerBiometricOrCredential(
                            if (enabled) "Confirm your identity to allow Zen OS Keyguard unlock prompts"
                            else "Confirm your identity to disable Zen OS Keyguard unlock prompts"
                        ) { verified ->
                            if (verified) {
                                AssistantDeviceAdminReceiver.setAssistantUnlockAllowed(this@MainActivity, enabled)
                                result.success(
                                    mapOf(
                                        "status" to "done",
                                        "assistant_unlock_enabled" to enabled
                                    )
                                )
                            } else {
                                result.success(
                                    mapOf(
                                        "status" to "auth_required",
                                        "assistant_unlock_enabled" to AssistantDeviceAdminReceiver.isAssistantUnlockAllowed(this@MainActivity),
                                        "error" to "Owner biometric or device credential confirmation was cancelled."
                                    )
                                )
                            }
                        }
                    }

                    "verifyOwnerCredential" -> {
                        val reason = call.argument<String>("reason")
                            ?: "Confirm your identity to continue"
                        verifyOwnerBiometricOrCredential(reason) { verified ->
                            result.success(mapOf("status" to if (verified) "verified" else "cancelled", "verified" to verified))
                        }
                    }

                    "lockDeviceNow" -> {
                        val dpm = getSystemService(Context.DEVICE_POLICY_SERVICE) as android.app.admin.DevicePolicyManager
                        val adminComponent = AssistantDeviceAdminReceiver.getComponentName(this@MainActivity)
                        if (dpm.isAdminActive(adminComponent)) {
                            dpm.lockNow()
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }

                    "unlockDevice" -> {
                        performSecureDeviceUnlock(result)
                    }

                    "openDefaultAssistantSettings" -> {
                        val intent = Intent(Settings.ACTION_VOICE_INPUT_SETTINGS).apply {
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        try {
                            startActivity(intent)
                            result.success(true)
                        } catch (_: Exception) {
                            val fallback = Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS).apply {
                                flags = Intent.FLAG_ACTIVITY_NEW_TASK
                            }
                            startActivity(fallback)
                            result.success(true)
                        }
                    }

                    "isNotificationListenerEnabled" -> {
                        result.success(AssistantNotificationListenerService.isEnabled(this@MainActivity))
                    }

                    "openNotificationListenerSettings" -> {
                        AssistantNotificationListenerService.openSettings(this@MainActivity)
                        result.success(true)
                    }

                    "isVolumeShortcutEnabled" -> {
                        result.success(
                            AssistantAccessibilityService.isVolumeShortcutEnabled(this@MainActivity)
                        )
                    }

                    "setVolumeShortcutEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        AssistantAccessibilityService.setVolumeShortcutEnabled(
                            this@MainActivity,
                            enabled
                        )
                        result.success(true)
                    }

                    "getActiveNotifications" -> {
                        val list = AssistantNotificationListenerService.getNotificationsList()
                        result.success(list)
                    }

                    "replyToNotification" -> {
                        val key = call.argument<String>("key") ?: ""
                        val replyText = call.argument<String>("replyText") ?: ""
                        if (key.isBlank() || replyText.isBlank()) {
                            result.success(false)
                        } else {
                            val replied = AssistantNotificationListenerService.reply(this@MainActivity, key, replyText)
                            result.success(replied)
                        }
                    }

                    "dismissNotification" -> {
                        val key = call.argument<String>("key") ?: ""
                        if (key.isBlank()) {
                            result.success(false)
                        } else {
                            result.success(AssistantNotificationListenerService.dismissNotification(key))
                        }
                    }

                    "updateTrayStatus" -> {
                        val isActive = call.argument<Boolean>("isActive") ?: false
                        val statusText = call.argument<String>("statusText")
                        val intent = Intent(this@MainActivity, AssistantForegroundService::class.java).apply {
                            action = AssistantForegroundService.ACTION_UPDATE_STATUS
                            putExtra(AssistantForegroundService.EXTRA_IS_ACTIVE, isActive)
                            putExtra(AssistantForegroundService.EXTRA_STATUS_TEXT, statusText)
                        }
                        startService(intent)
                        result.success(true)
                    }

                    "writeAudioChunk" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        if (bytes != null) {
                            AssistantForegroundService.instance?.writeAudioChunk(bytes)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }

                    "flushAudio" -> {
                        AssistantForegroundService.instance?.flushAudio()
                        result.success(true)
                    }

                    "takeScreenCapture" -> {
                        accessibilityController?.takeScreenCapture { res ->
                            runOnUiThread { result.success(res.getOrNull()) }
                        } ?: result.success(null)
                    }

                    "captureScreenWithSom" -> {
                        val allInteractive = call.argument<Boolean>("annotateAllInteractive") ?: false
                        val ctrl = accessibilityController
                        if (ctrl == null) {
                            result.success(
                                mapOf(
                                    "status" to "accessibility_unavailable",
                                    "redacted" to false,
                                    "som_marks" to emptyList<Map<String, Any>>(),
                                    "jpeg_bytes" to null
                                )
                            )
                        } else {
                            ctrl.captureScreenWithSom(allInteractive) { res ->
                                runOnUiThread {
                                    val dto = res.getOrNull()
                                    if (dto != null) {
                                        val out = mutableMapOf<String, Any>(
                                            "status" to dto.status,
                                            "redacted" to dto.redacted,
                                            "som_marks" to dto.somMarks
                                        )
                                        dto.screenshotJpeg?.let { out["jpeg_bytes"] = it }
                                        dto.error?.let { out["error"] = it }
                                        result.success(out)
                                    } else {
                                        result.success(
                                            mapOf(
                                                "status" to "error",
                                                "redacted" to false,
                                                "som_marks" to emptyList<Map<String, Any>>()
                                            )
                                        )
                                    }
                                }
                            }
                        }
                    }

                    "waitForUiSettled" -> {
                        val quietMs = (call.argument<Int>("quietWindowMs") ?: 200).toLong()
                        val maxWaitMs = (call.argument<Int>("maxWaitMs") ?: 1500).toLong()
                        val ctrl = accessibilityController
                        if (ctrl == null) {
                            result.success(
                                mapOf(
                                    "settled" to true,
                                    "waited_ms" to 0L,
                                    "ui_tree_hash" to "unavailable"
                                )
                            )
                        } else {
                            ctrl.waitForUiSettled(quietMs, maxWaitMs) { res ->
                                runOnUiThread {
                                    val dto = res.getOrNull()
                                    if (dto != null) {
                                        val out = mutableMapOf<String, Any>(
                                            "settled" to dto.settled,
                                            "waited_ms" to dto.waitedMs
                                        )
                                        dto.uiTreeHash?.let { out["ui_tree_hash"] = it }
                                        result.success(out)
                                    } else {
                                        result.success(mapOf("settled" to true, "waited_ms" to 0L))
                                    }
                                }
                            }
                        }
                    }

                    "getSystemInterruptState" -> {
                        val dto = accessibilityController?.getSystemInterruptState()
                        if (dto != null) {
                            result.success(
                                mapOf(
                                    "interrupted" to dto.interrupted,
                                    "interrupt_type" to dto.interruptType,
                                    "call_state" to dto.callState,
                                    "is_permission_dialog" to dto.isPermissionDialog,
                                    "is_low_battery_dialog" to dto.isLowBatteryDialog
                                )
                            )
                        } else {
                            result.success(
                                mapOf(
                                    "interrupted" to false,
                                    "interrupt_type" to "none",
                                    "call_state" to "idle",
                                    "is_permission_dialog" to false,
                                    "is_low_battery_dialog" to false
                                )
                            )
                        }
                    }

                    "resolvePermissionModal" -> {
                        val allow = call.argument<Boolean>("allow") ?: false
                        result.success(accessibilityController?.resolvePermissionModal(allow) ?: false)
                    }

                    "getAppShortcuts" -> {
                        val pkg = call.argument<String>("packageName")
                        result.success(queryLauncherShortcuts(pkg))
                    }

                    "launchAppShortcut" -> {
                        val pkg = call.argument<String>("packageName") ?: ""
                        val shortcutId = call.argument<String>("shortcutId") ?: ""
                        result.success(startLauncherShortcut(pkg, shortcutId))
                    }

                    "getShizukuStatus" -> {
                        result.success(ShizukuBridge.getStatus(this@MainActivity))
                    }

                    "requestShizukuPermission" -> {
                        result.success(ShizukuBridge.requestPermission())
                    }

                    "executeShizukuCommand" -> {
                        val command = call.argument<String>("command") ?: ""
                        val timeoutSec = (call.argument<Int>("timeoutSec") ?: 10).toLong()
                        Executors.newSingleThreadExecutor().execute {
                            val res = ShizukuBridge.executeCommand(this@MainActivity, command, timeoutSec)
                            runOnUiThread {
                                result.success(res)
                            }
                        }
                    }

                    "toggleShizukuSetting" -> {
                        val setting = call.argument<String>("setting") ?: ""
                        val enabled = call.argument<Boolean>("enabled") ?: true
                        Executors.newSingleThreadExecutor().execute {
                            val res = ShizukuBridge.toggleSystemSetting(this@MainActivity, setting, enabled)
                            runOnUiThread {
                                result.success(res)
                            }
                        }
                    }

                    "scanDynamicSensitivePackages" -> {
                        Executors.newSingleThreadExecutor().execute {
                            val detected = discoverDynamicSensitivePackages()
                            AssistantAccessibilityService.setDynamicHeuristicPackagesStatic(detected)
                            runOnUiThread {
                                result.success(detected)
                            }
                        }
                    }

                    "openRestrictedSettingsAppInfo" -> {
                        try {
                            val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                data = Uri.parse("package:$packageName")
                                flags = Intent.FLAG_ACTIVITY_NEW_TASK
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }

                    "inputText" -> {
                        val text = call.argument<String>("text") ?: ""
                        val viewId = call.argument<String>("viewId")
                        result.success(accessibilityController?.inputText(text, viewId) ?: false)
                    }

                    "scroll" -> {
                        val forward = call.argument<Boolean>("forward") ?: true
                        result.success(accessibilityController?.scroll(forward) ?: false)
                    }

                    "startHotwordListening" -> {
                        val hotwords = call.argument<List<String>>("hotwords") ?: emptyList()
                        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                            requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 102)
                            result.success(false)
                        } else {
                            // Prefer the service-owned detector so there is only one
                            // SpeechRecognizer active and it survives when the activity is
                            // backgrounded (e.g. after tapping the accessibility button).
                            val detector = AssistantForegroundService.instance?.getHotwordDetector()
                                ?: hotwordDetector
                            if (detector != null) {
                                if (hotwords.isNotEmpty()) {
                                    detector.updateHotwords(hotwords)
                                }
                                detector.startListening()
                                result.success(true)
                            } else {
                                result.success(false)
                            }
                        }
                    }

                    "stopHotwordListening" -> {
                        val detector = AssistantForegroundService.instance?.getHotwordDetector()
                            ?: hotwordDetector
                        detector?.stopListening()
                        result.success(true)
                    }

                    "isHotwordListening" -> {
                        val detector = AssistantForegroundService.instance?.getHotwordDetector()
                            ?: hotwordDetector
                        val isListening = detector?.isListening() ?: false
                        result.success(isListening)
                    }

                    "speakText" -> {
                        val text = call.argument<String>("text") ?: ""
                        if (text.isNotEmpty()) {
                            val ok = speak(text)
                            result.success(ok)
                        } else {
                            result.success(false)
                        }
                    }

                    "stopSpeaking" -> {
                        pendingTtsQueue.clear()
                        textToSpeech?.stop()
                        hotwordDetector?.resumeListening()
                        result.success(true)
                    }

                    "isUsageAccessGranted" -> {
                        result.success(isUsageAccessGranted())
                    }

                    "requestUsageAccess" -> {
                        val intent = Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS).apply {
                            flags = Intent.FLAG_ACTIVITY_NEW_TASK
                        }
                        try {
                            startActivity(intent)
                        } catch (e: Exception) {
                            // Fallback to generic app settings if exact page unavailable
                            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                data = Uri.parse("package:$packageName")
                                flags = Intent.FLAG_ACTIVITY_NEW_TASK
                            })
                        }
                        result.success(true)
                    }

                    "sendSms" -> {
                        val phoneNumber = call.argument<String>("phoneNumber") ?: ""
                        val message = call.argument<String>("message") ?: ""
                        val ctrl = telephonyController
                        if (ctrl != null) {
                            val res = ctrl.sendSms(phoneNumber, message)
                            val out = mutableMapOf<String, Any>("status" to res.status)
                            res.phoneNumber?.let { out["phone_number"] = it }
                            res.message?.let { out["message"] = it }
                            res.error?.let { out["error"] = it }
                            result.success(out)
                        } else {
                            result.success(mapOf("status" to "error", "error" to "Telephony controller unavailable"))
                        }
                    }

                    "getSmsMessages" -> {
                        val limit = (call.argument<Int>("limit") ?: 50).toLong()
                        val ctrl = telephonyController
                        if (ctrl != null) {
                            val res = ctrl.getSmsMessages(limit)
                            val list = res.messages.filterNotNull().map { m ->
                                mapOf(
                                    "id" to m.id,
                                    "address" to m.address,
                                    "body" to m.body,
                                    "date" to m.date,
                                    "type" to m.type
                                )
                            }
                            val out = mutableMapOf<String, Any>(
                                "status" to res.status,
                                "count" to res.count,
                                "messages" to list
                            )
                            res.error?.let { out["error"] = it }
                            result.success(out)
                        } else {
                            result.success(mapOf("status" to "error", "error" to "Telephony controller unavailable"))
                        }
                    }

                    "makeCall" -> {
                        val phoneNumber = call.argument<String>("phoneNumber") ?: ""
                        val ctrl = telephonyController
                        if (ctrl != null) {
                            val res = ctrl.makeCall(phoneNumber)
                            val out = mutableMapOf<String, Any>("status" to res.status)
                            res.phoneNumber?.let { out["phone_number"] = it }
                            res.error?.let { out["error"] = it }
                            result.success(out)
                        } else {
                            result.success(mapOf("status" to "error", "error" to "Telephony controller unavailable"))
                        }
                    }

                    "operateDialerCall" -> {
                        val contactName = call.argument<String>("contactName") ?: ""
                        val phoneNumber = call.argument<String>("phoneNumber") ?: ""
                        val simSlot = call.argument<Int>("simSlot") ?: 1
                        val simName = call.argument<String>("simName")

                        operateDialerCall(contactName, phoneNumber, simSlot, simName) { res ->
                            runOnUiThread { result.success(res) }
                        }
                    }

                    "isTelephonyAvailable" -> {
                        val ctrl = telephonyController
                        result.success(ctrl?.isTelephonyAvailable() ?: false)
                    }

                    "getNetworkInfo" -> {
                        val ctrl = telephonyController
                        if (ctrl != null) {
                            val res = ctrl.getNetworkInfo()
                            val out = mutableMapOf<String, Any>(
                                "status" to res.status,
                                "network_type" to res.networkType,
                                "carrier" to res.carrier,
                                "platform" to res.platform
                            )
                            res.error?.let { out["error"] = it }
                            result.success(out)
                        } else {
                            result.success(mapOf("status" to "error", "error" to "Telephony controller unavailable"))
                        }
                    }

                    "getBatteryStatus" -> {
                        result.success(queryBatteryStatus())
                    }

                    "getStorageInfo" -> {
                        result.success(queryStorageAndMemoryInfo())
                    }

                    "getVolume" -> {
                        val stream = call.argument<String>("stream") ?: "media"
                        result.success(queryVolumeInfo(stream))
                    }

                    "setVolume" -> {
                        val stream = call.argument<String>("stream") ?: "media"
                        val level = call.argument<Int>("level")
                        val action = call.argument<String>("action")
                        result.success(adjustDeviceVolume(stream, level, action))
                    }

                    "setRingerMode" -> {
                        val mode = call.argument<String>("mode") ?: "normal"
                        result.success(updateRingerMode(mode))
                    }

                    "controlMedia" -> {
                        val command = call.argument<String>("command") ?: "play_pause"
                        result.success(dispatchMediaControl(command))
                    }

                    "setBrightness" -> {
                        val level = call.argument<Int>("level")
                        val auto = call.argument<Boolean>("auto")
                        result.success(updateScreenBrightness(level, auto))
                    }

                    "toggleFlashlight" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: true
                        result.success(setTorchEnabled(enabled))
                    }

                    "setAlarm" -> {
                        val hour = call.argument<Int>("hour") ?: 7
                        val minutes = call.argument<Int>("minutes") ?: 0
                        val message = call.argument<String>("message")
                        val skipUi = call.argument<Boolean>("skipUi") ?: true
                        result.success(scheduleAlarmIntent(hour, minutes, message, skipUi))
                    }

                    "setTimer" -> {
                        val seconds = call.argument<Int>("seconds") ?: 60
                        val message = call.argument<String>("message")
                        val skipUi = call.argument<Boolean>("skipUi") ?: true
                        result.success(scheduleTimerIntent(seconds, message, skipUi))
                    }

                    "createCalendarEvent" -> {
                        val title = call.argument<String>("title") ?: "Event"
                        val description = call.argument<String>("description")
                        val location = call.argument<String>("location")
                        val beginMs = call.argument<Number>("beginMs")?.toLong()
                        val endMs = call.argument<Number>("endMs")?.toLong()
                        val allDay = call.argument<Boolean>("allDay") ?: false
                        result.success(
                            insertCalendarEventIntent(
                                title,
                                description,
                                location,
                                beginMs,
                                endMs,
                                allDay
                            )
                        )
                    }

                    "shareContent" -> {
                        val text = call.argument<String>("text") ?: ""
                        val subject = call.argument<String>("subject")
                        result.success(launchShareSheet(text, subject))
                    }

                    "configureApprovalBackend" -> {
                        ApprovalNotifier.configure(
                            applicationContext,
                            call.argument<String>("serverUrl"),
                            call.argument<String>("authToken"),
                            call.argument<String>("signingSecret"),
                        )
                        result.success(true)
                    }

                    "showApprovalNotifications" -> {
                        val items = call.argument<List<*>>("items") ?: emptyList<Any?>()
                        ApprovalNotifier.showAll(applicationContext, items)
                        result.success(true)
                    }

                    "dismissApprovalNotifications" -> {
                        ApprovalNotifier.dismissAll(applicationContext)
                        result.success(true)
                    }

                    else -> {
                        result.notImplemented()
                    }
                }
            }
        }

        // Register this channel in the foreground service so it can deliver hotword
        // and transcript callbacks to Flutter even when the activity is backgrounded.
        AssistantForegroundService.methodChannel = methodChannel

        // NetMesh bridge: Dart <-> Kotlin SDK runtime. The runtime lives
        // in NetMeshRuntime (owned by AssistantForegroundService); these
        // channels are thin pass-throughs.
        val netMeshChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            NetMeshRuntime.DART_CHANNEL
        )
        NetMeshRuntime.dartChannel = netMeshChannel

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.veldrine.zen_ai/netmesh"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val displayName = call.argument<String>("displayName") ?: "device-assistant"
                    @Suppress("UNCHECKED_CAST")
                    val capabilities =
                        (call.argument<List<String>>("capabilities") ?: emptyList())
                    val port = call.argument<Int>("port") ?: 0
                    val advertise = call.argument<Boolean>("advertise") ?: false
                    val expectedPeer = call.argument<String>("expectedPeer") ?: ""
                    Executors.newSingleThreadExecutor().execute {
                        try {
                            val status = NetMeshRuntime.ensureStarted(
                                this@MainActivity,
                                displayName,
                                capabilities,
                                port,
                                advertise,
                                expectedPeer,
                            )
                            runOnUiThread { result.success(status) }
                        } catch (e: Exception) {
                            runOnUiThread {
                                result.error("netmesh_start", e.message, null)
                            }
                        }
                    }
                }

                "stop" -> {
                    NetMeshRuntime.stop()
                    result.success(true)
                }

                "status" -> result.success(NetMeshRuntime.status())

                "peerId" -> result.success(NetMeshRuntime.peerId ?: "")

                "addPeer" -> {
                    val peerId = call.argument<String>("peerId") ?: ""
                    val address = call.argument<String>("address") ?: ""
                    if (peerId.isNotEmpty() && address.isNotEmpty()) {
                        NetMeshRuntime.addPeer(peerId, address)
                        result.success(true)
                    } else {
                        result.error("bad_args", "peerId and address are required", null)
                    }
                }

                "callSkill" -> {
                    val peerId = call.argument<String>("peerId") ?: ""
                    val skill = call.argument<String>("skill") ?: ""
                    val params = call.argument<String>("params") ?: "{}"
                    if (peerId.isEmpty() || skill.isEmpty()) {
                        result.error("bad_args", "peerId and skill are required", null)
                    } else {
                        Executors.newSingleThreadExecutor().execute {
                            try {
                                val out = NetMeshRuntime.callSkill(peerId, skill, params)
                                runOnUiThread { result.success(out) }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("netmesh_call", e.message, null)
                                }
                            }
                        }
                    }
                }

                else -> result.notImplemented()
            }
        }

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.veldrine.zen_ai/netmesh_events"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                NetMeshRuntime.eventSink = events
            }

            override fun onCancel(arguments: Any?) {
                NetMeshRuntime.eventSink = null
            }
        })

        // Forward active package changes and sensitive shield alerts to Flutter
        AssistantAccessibilityService.instance?.onWindowStateChangedListener = { pkg, isProtected ->
            runOnUiThread {
                deviceEventsApi?.onActivePackageChanged(PackageChangedEventDto(pkg, isProtected))
                methodChannel?.invokeMethod(
                    "onActivePackageChanged",
                    mapOf("packageName" to pkg, "isProtected" to isProtected)
                )
            }
        }

        // Forward top bar tray actions (Toggle Voice, Exit) to Flutter
        AssistantForegroundService.onTrayActionListener = { action ->
            runOnUiThread {
                deviceEventsApi?.onTrayAction(action)
                methodChannel?.invokeMethod(
                    "onTrayAction",
                    mapOf("action" to action)
                )
            }
        }
    }

    private fun initTextToSpeech() {
        textToSpeech = TextToSpeech(this) { status ->
            if (status == TextToSpeech.SUCCESS) {
                var langResult = textToSpeech?.setLanguage(Locale.getDefault())
                if (langResult == TextToSpeech.LANG_MISSING_DATA || langResult == TextToSpeech.LANG_NOT_SUPPORTED) {
                    textToSpeech?.setLanguage(Locale.US)
                }

                textToSpeech?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String?) {
                        hotwordDetector?.pauseListening()
                        runOnUiThread {
                            deviceEventsApi?.onTtsStateChanged(true)
                            methodChannel?.invokeMethod("onTtsStarted", null)
                        }
                    }

                    override fun onDone(utteranceId: String?) {
                        hotwordDetector?.resumeListening()
                        runOnUiThread {
                            deviceEventsApi?.onTtsStateChanged(false)
                            methodChannel?.invokeMethod("onTtsCompleted", null)
                        }
                    }

                    @Deprecated("Deprecated in Java")
                    override fun onError(utteranceId: String?) {
                        hotwordDetector?.resumeListening()
                        runOnUiThread {
                            deviceEventsApi?.onTtsStateChanged(false)
                            methodChannel?.invokeMethod("onTtsCompleted", null)
                        }
                    }

                    override fun onError(utteranceId: String?, errorCode: Int) {
                        hotwordDetector?.resumeListening()
                        runOnUiThread {
                            deviceEventsApi?.onTtsStateChanged(false)
                            methodChannel?.invokeMethod("onTtsCompleted", null)
                        }
                    }
                })

                isTtsInitialized = true
                for (pending in pendingTtsQueue) {
                    speak(pending)
                }
                pendingTtsQueue.clear()
            }
        }
    }

    private fun speak(text: String): Boolean {
        if (!isTtsInitialized || textToSpeech == null) {
            pendingTtsQueue.add(text)
            return true
        }
        val params = Bundle().apply {
            putString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID, "device_assistant_${System.currentTimeMillis()}")
        }
        val res = textToSpeech?.speak(text, TextToSpeech.QUEUE_FLUSH, params, "device_assistant_tts")
        return res == TextToSpeech.SUCCESS
    }

    /**
     * Resolves and launches an application by package name or human-readable app label.
     *
     * Scoring (highest wins, ties broken by shorter label = more specific):
     *   100 – exact package name match
     *    90 – exact label match (case-insensitive)
     *    80 – label contains the full query as a contiguous substring
     *    70 – all query words appear as word-boundary tokens in the label
     *    50 – all normalized query tokens are present in normalized label
     *    20 – label contains any single query word
     */
    private fun resolveAndLaunchApp(query: String): Boolean {
        if (query.isBlank()) return false
        val cleanQuery = query.trim()
        val lowerQuery = cleanQuery.lowercase()

        // ── 1. Direct exact package name ────────────────────────────────────
        val directIntent = packageManager.getLaunchIntentForPackage(cleanQuery)
        if (directIntent != null) {
            directIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(directIntent)
            return true
        }

        // ── 2. Enumerate all launcher activities ────────────────────────────
        val launcherIntent = Intent(Intent.ACTION_MAIN, null).apply {
            addCategory(Intent.CATEGORY_LAUNCHER)
        }
        val resolveList = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.queryIntentActivities(
                launcherIntent,
                android.content.pm.PackageManager.ResolveInfoFlags.of(0L)
            )
        } else {
            @Suppress("DEPRECATION")
            packageManager.queryIntentActivities(launcherIntent, 0)
        }

        // ── 3. Score every candidate ─────────────────────────────────────────
        data class ScoredApp(val pkg: String, val label: String, val score: Int)

        val queryWords = lowerQuery.split(Regex("\\s+")).filter { it.isNotBlank() }
        val normalizedQuery = lowerQuery.replace(Regex("[^a-z0-9\\s]"), "").trim()
        val normalizedQueryTokens = normalizedQuery.split(Regex("\\s+")).filter { it.isNotBlank() }

        val scored = mutableListOf<ScoredApp>()

        for (info in resolveList) {
            val pkg = info.activityInfo.packageName
            val label = info.loadLabel(packageManager).toString().trim()
            val lowerLabel = label.lowercase()
            val lowerPkg = pkg.lowercase()
            val normalizedLabel = lowerLabel.replace(Regex("[^a-z0-9\\s]"), "").trim()

            var score = 0

            when {
                // Exact package name (case-insensitive)
                lowerPkg == lowerQuery -> score = 100

                // Exact label
                lowerLabel == lowerQuery -> score = 90

                // Full query substring in label (e.g. "chrome dev" in "google chrome dev")
                lowerLabel.contains(lowerQuery) -> score = 80

                // Full normalized query in normalized label
                normalizedLabel.contains(normalizedQuery) -> score = 75

                // All query words appear as word-boundary tokens in label
                queryWords.isNotEmpty() && queryWords.all { w ->
                    lowerLabel.split(Regex("[\\s\\-_.:]+")).any { token -> token == w }
                } -> score = 70

                // All query words appear somewhere in label
                queryWords.isNotEmpty() && queryWords.all { w -> lowerLabel.contains(w) } -> score = 60

                // All normalized tokens present in normalized label
                normalizedQueryTokens.isNotEmpty() && normalizedQueryTokens.all { t ->
                    normalizedLabel.contains(t)
                } -> score = 50

                // Package contains all query words
                queryWords.isNotEmpty() && queryWords.all { w -> lowerPkg.contains(w) } -> score = 45

                // Any single query word in label (last-resort)
                queryWords.any { w -> w.length >= 4 && lowerLabel.contains(w) } -> score = 20

                // Any single query word in package
                queryWords.any { w -> w.length >= 4 && lowerPkg.contains(w) } -> score = 10
            }

            if (score > 0) {
                scored.add(ScoredApp(pkg, label, score))
            }
        }

        if (scored.isEmpty()) {
            // ── 4. Common alias fallback ──────────────────────────────────────
            return tryCommonAliases(lowerQuery)
        }

        // Sort: highest score first, then shortest label (more specific name wins)
        val best = scored.sortedWith(compareByDescending<ScoredApp> { it.score }.thenBy { it.label.length })
            .firstOrNull() ?: return tryCommonAliases(lowerQuery)

        val intent = packageManager.getLaunchIntentForPackage(best.pkg) ?: return false
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        startActivity(intent)
        return true
    }

    /** Attempts to launch an app via well-known package aliases for common app names. */
    private fun tryCommonAliases(lowerQuery: String): Boolean {
        val commonAliases = mapOf(
            "camera" to listOf("com.google.android.GoogleCamera", "com.android.camera", "com.sec.android.app.camera"),
            "photos" to listOf("com.google.android.apps.photos", "com.android.gallery3d", "com.sec.android.gallery3d"),
            "gallery" to listOf("com.google.android.apps.photos", "com.android.gallery3d", "com.sec.android.gallery3d"),
            "browser" to listOf("com.android.chrome", "org.mozilla.firefox", "com.sec.android.app.sbrowser"),
            "chrome" to listOf("com.android.chrome"),
            "settings" to listOf("com.android.settings"),
            "clock" to listOf("com.google.android.deskclock", "com.android.deskclock", "com.sec.android.app.clockpackage"),
            "calculator" to listOf("com.google.android.calculator", "com.android.calculator2", "com.sec.android.app.popupcalculator"),
            "calendar" to listOf("com.google.android.calendar", "com.android.calendar", "com.samsung.android.calendar"),
            "contacts" to listOf("com.google.android.contacts", "com.android.contacts", "com.samsung.android.app.contacts"),
            "maps" to listOf("com.google.android.apps.maps"),
            "youtube" to listOf("com.google.android.youtube"),
            "gmail" to listOf("com.google.android.gm"),
            "messages" to listOf("com.google.android.apps.messaging", "com.android.mms", "com.samsung.android.messaging"),
            "phone" to listOf("com.google.android.dialer", "com.android.dialer", "com.samsung.android.dialer"),
            "dialer" to listOf("com.google.android.dialer", "com.android.dialer", "com.samsung.android.dialer")
        )
        for ((alias, packages) in commonAliases) {
            if (lowerQuery.contains(alias)) {
                for (pkg in packages) {
                    val intent = packageManager.getLaunchIntentForPackage(pkg)
                    if (intent != null) {
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                        return true
                    }
                }
            }
        }
        return false
    }

    private fun launchSystemIntent(action: String, uriStr: String?, extras: Map<String, Any>): Boolean {
        return try {
            val intent = when (action.lowercase()) {
                "dial", "call" -> {
                    val uri = if (!uriStr.isNullOrBlank()) Uri.parse(uriStr) else null
                    if (uri != null) Intent(Intent.ACTION_DIAL, uri) else Intent(Intent.ACTION_DIAL)
                }
                "sms", "send_sms" -> {
                    val uri = if (!uriStr.isNullOrBlank()) Uri.parse(uriStr) else Uri.parse("smsto:")
                    Intent(Intent.ACTION_SENDTO, uri).apply {
                        extras["sms_body"]?.let { putExtra("sms_body", it.toString()) }
                    }
                }
                "settings" -> {
                    val settingType = extras["type"]?.toString()?.lowercase()
                    when (settingType) {
                        "wifi" -> Intent(Settings.ACTION_WIFI_SETTINGS)
                        "internet", "connectivity" -> {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                Intent(Settings.Panel.ACTION_INTERNET_CONNECTIVITY)
                            } else {
                                Intent(Settings.ACTION_WIFI_SETTINGS)
                            }
                        }
                        "bluetooth" -> Intent(Settings.ACTION_BLUETOOTH_SETTINGS)
                        "airplane", "flight" -> Intent(Settings.ACTION_AIRPLANE_MODE_SETTINGS)
                        "location", "gps" -> Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)
                        "nfc" -> Intent(Settings.ACTION_NFC_SETTINGS)
                        "hotspot", "tethering" -> Intent(Settings.ACTION_WIRELESS_SETTINGS)
                        "sound", "volume" -> Intent(Settings.ACTION_SOUND_SETTINGS)
                        "display", "brightness" -> Intent(Settings.ACTION_DISPLAY_SETTINGS)
                        "date", "time" -> Intent(Settings.ACTION_DATE_SETTINGS)
                        "battery", "power" -> Intent(Settings.ACTION_BATTERY_SAVER_SETTINGS)
                        "storage" -> Intent(Settings.ACTION_INTERNAL_STORAGE_SETTINGS)
                        "security" -> Intent(Settings.ACTION_SECURITY_SETTINGS)
                        "dnd", "zen", "notification_policy" ->
                            Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS)
                        "locale", "language" -> Intent(Settings.ACTION_LOCALE_SETTINGS)
                        "apps", "applications" -> Intent(Settings.ACTION_MANAGE_APPLICATIONS_SETTINGS)
                        "accessibility" -> Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                        "assistant", "voice" -> Intent(Settings.ACTION_VOICE_INPUT_SETTINGS)
                        else -> Intent(Settings.ACTION_SETTINGS)
                    }
                }
                "alarm", "set_alarm" -> {
                    Intent(android.provider.AlarmClock.ACTION_SET_ALARM).apply {
                        extras["hour"]?.let { putExtra(android.provider.AlarmClock.EXTRA_HOUR, (it as? Number)?.toInt() ?: 0) }
                        extras["minutes"]?.let { putExtra(android.provider.AlarmClock.EXTRA_MINUTES, (it as? Number)?.toInt() ?: 0) }
                        extras["message"]?.let { putExtra(android.provider.AlarmClock.EXTRA_MESSAGE, it.toString()) }
                        putExtra(android.provider.AlarmClock.EXTRA_SKIP_UI, false)
                    }
                }
                "show_alarms" -> Intent(android.provider.AlarmClock.ACTION_SHOW_ALARMS)
                "camera" -> Intent(android.provider.MediaStore.ACTION_IMAGE_CAPTURE)
                "view", "browse" -> {
                    val uri = if (!uriStr.isNullOrBlank()) Uri.parse(uriStr) else null
                    if (uri != null) Intent(Intent.ACTION_VIEW, uri) else return false
                }
                "search", "web_search" -> {
                    Intent(Intent.ACTION_WEB_SEARCH).apply {
                        extras["query"]?.let { putExtra(android.app.SearchManager.QUERY, it.toString()) }
                    }
                }
                "contacts" -> Intent(Intent.ACTION_VIEW, android.provider.ContactsContract.Contacts.CONTENT_URI)
                else -> {
                    val uri = if (!uriStr.isNullOrBlank()) Uri.parse(uriStr) else null
                    if (uri != null) Intent(action, uri) else Intent(action)
                }
            }

            intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK
            startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun getInstalledAppsList(): List<Map<String, String>> {
        val launcherIntent = Intent(Intent.ACTION_MAIN, null).apply {
            addCategory(Intent.CATEGORY_LAUNCHER)
        }
        val resolveList = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.queryIntentActivities(
                launcherIntent,
                android.content.pm.PackageManager.ResolveInfoFlags.of(0L)
            )
        } else {
            @Suppress("DEPRECATION")
            packageManager.queryIntentActivities(launcherIntent, 0)
        }

        val result = mutableListOf<Map<String, String>>()
        for (info in resolveList) {
            val pkg = info.activityInfo.packageName
            val label = info.loadLabel(packageManager).toString().trim()
            result.add(mapOf("appName" to label, "packageName" to pkg))
        }
        return result
    }

    private fun queryDeviceContacts(filter: String?): List<Map<String, String>> {
        val contacts = mutableListOf<Map<String, String>>()
        if (checkSelfPermission(android.Manifest.permission.READ_CONTACTS) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(android.Manifest.permission.READ_CONTACTS), 103)
            return contacts
        }

        try {
            val uri = android.provider.ContactsContract.CommonDataKinds.Phone.CONTENT_URI
            val projection = arrayOf(
                android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                android.provider.ContactsContract.CommonDataKinds.Phone.NUMBER
            )
            val selection = if (!filter.isNullOrBlank()) {
                "${android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} LIKE ?"
            } else null
            val selectionArgs = if (!filter.isNullOrBlank()) arrayOf("%$filter%") else null

            contentResolver.query(uri, projection, selection, selectionArgs, null)?.use { cursor ->
                val nameIdx = cursor.getColumnIndex(android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME)
                val numberIdx = cursor.getColumnIndex(android.provider.ContactsContract.CommonDataKinds.Phone.NUMBER)
                while (cursor.moveToNext()) {
                    val name = if (nameIdx != -1) cursor.getString(nameIdx) ?: "" else ""
                    val number = if (numberIdx != -1) cursor.getString(numberIdx) ?: "" else ""
                    if (name.isNotEmpty() || number.isNotEmpty()) {
                        contacts.add(mapOf("name" to name, "phoneNumber" to number))
                    }
                }
            }
        } catch (_: Exception) {}
        return contacts
    }

    private fun isAccessibilityServiceEnabled(context: Context): Boolean {
        val expectedComponentName = "${context.packageName}/${AssistantAccessibilityService::class.java.canonicalName}"
        val enabledServices = Settings.Secure.getString(
            context.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ) ?: return false

        return enabledServices.split(":").any { it.equals(expectedComponentName, ignoreCase = true) }
    }

    /**
     * Returns true if the user has granted Package Usage Stats (Usage Access) permission.
     * Required for PACKAGE_USAGE_STATS which is an AppOps permission, not a runtime permission.
     */
    private fun isUsageAccessGranted(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            try {
                val appOps = getSystemService(Context.APP_OPS_SERVICE) as android.app.AppOpsManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    appOps.unsafeCheckOpNoThrow(
                        android.app.AppOpsManager.OPSTR_GET_USAGE_STATS,
                        android.os.Process.myUid(),
                        packageName
                    )
                } else {
                    @Suppress("DEPRECATION")
                    appOps.checkOpNoThrow(
                        android.app.AppOpsManager.OPSTR_GET_USAGE_STATS,
                        android.os.Process.myUid(),
                        packageName
                    )
                }
                mode == android.app.AppOpsManager.MODE_ALLOWED
            } catch (e: Exception) {
                false
            }
        } else {
            true
        }
    }

    private fun operateDialerCall(
        contactName: String,
        phoneNumberArg: String,
        simSlot: Int,
        simName: String?,
        callback: (Map<String, Any?>) -> Unit
    ) {
        var resolvedNumber = phoneNumberArg.trim()
        var resolvedName = contactName.trim()

        // 1. Resolve contact number from device contacts if not provided
        if (resolvedNumber.isEmpty() && resolvedName.isNotEmpty()) {
            try {
                val cursor = contentResolver.query(
                    android.provider.ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                    arrayOf(
                        android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                        android.provider.ContactsContract.CommonDataKinds.Phone.NUMBER
                    ),
                    "${android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} LIKE ?",
                    arrayOf("%$resolvedName%"),
                    null
                )
                cursor?.use { c ->
                    if (c.moveToFirst()) {
                        val nameIdx = c.getColumnIndex(android.provider.ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME)
                        val numIdx = c.getColumnIndex(android.provider.ContactsContract.CommonDataKinds.Phone.NUMBER)
                        if (nameIdx >= 0) resolvedName = c.getString(nameIdx)
                        if (numIdx >= 0) resolvedNumber = c.getString(numIdx)
                    }
                }
            } catch (_: Exception) {}
        }

        // 2. Launch Default Phone / Dialer App
        try {
            val dialIntent = if (resolvedNumber.isNotEmpty()) {
                Intent(Intent.ACTION_DIAL, Uri.parse("tel:${Uri.encode(resolvedNumber)}")).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                }
            } else {
                val telecomManager = getSystemService(Context.TELECOM_SERVICE) as? android.telecom.TelecomManager
                val defaultDialer = telecomManager?.defaultDialerPackage
                if (defaultDialer != null) {
                    packageManager.getLaunchIntentForPackage(defaultDialer)?.apply {
                        flags = Intent.FLAG_ACTIVITY_NEW_TASK
                    } ?: Intent(Intent.ACTION_DIAL).apply { flags = Intent.FLAG_ACTIVITY_NEW_TASK }
                } else {
                    Intent(Intent.ACTION_DIAL).apply { flags = Intent.FLAG_ACTIVITY_NEW_TASK }
                }
            }

            startActivity(dialIntent)
        } catch (e: Exception) {
            callback(mapOf(
                "status" to "error",
                "error" to "Failed to launch default dialer: ${e.message}"
            ))
            return
        }

        // 3. UI Automation via Accessibility Service
        val scheduler = Executors.newSingleThreadScheduledExecutor()
        scheduler.schedule({
            try {
                val service = AssistantAccessibilityService.instance
                if (service == null) {
                    callback(mapOf(
                        "status" to "dialer_opened",
                        "contact_name" to resolvedName,
                        "phone_number" to resolvedNumber,
                        "warning" to "Dialer opened, but Accessibility Service is disabled. Please enable it in Settings for automated dialing and SIM selection."
                    ))
                    return@schedule
                }

                // If number was unknown and only contact name is present, search in dialer
                if (resolvedNumber.isEmpty() && resolvedName.isNotEmpty()) {
                    service.inputText(resolvedName)
                    Thread.sleep(700)
                    service.findAndClickContact(resolvedName)
                    Thread.sleep(500)
                }

                // Click Call button in dialer UI
                val callClicked = service.clickCallButton()

                // Wait briefly for dual SIM chooser dialog / bottom sheet
                Thread.sleep(700)
                val simChosen = service.chooseSimCard(simSlot, simName)

                callback(mapOf(
                    "status" to "calling",
                    "contact_name" to resolvedName,
                    "phone_number" to resolvedNumber,
                    "sim_slot" to simSlot,
                    "sim_name" to simName,
                    "call_button_clicked" to callClicked,
                    "sim_chosen" to simChosen,
                    "method" to "dialer_ui_automation"
                ))
            } catch (e: Exception) {
                callback(mapOf(
                    "status" to "error",
                    "error" to (e.message ?: "Automation error")
                ))
            } finally {
                scheduler.shutdown()
            }
        }, 1200, TimeUnit.MILLISECONDS)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 102 && grantResults.isNotEmpty() && grantResults[0] == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            runOnUiThread {
                methodChannel?.invokeMethod("onMicrophonePermissionGranted", null)
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CONFIRM_CREDENTIAL) {
            val cb = pendingCredentialCallback
            pendingCredentialCallback = null
            val ok = resultCode == android.app.Activity.RESULT_OK
            if (ok) {
                AssistantDeviceAdminReceiver.recordOwnerUnlockSuccess(this)
            }
            cb?.invoke(ok)
        }
    }

    override fun onDestroy() {
        hotwordDetector?.stopListening()
        textToSpeech?.stop()
        textToSpeech?.shutdown()
        // Clear static reference to avoid leaking a dead channel
        if (AssistantForegroundService.methodChannel == methodChannel) {
            AssistantForegroundService.methodChannel = null
        }
        super.onDestroy()
    }

    private fun resolveAudioStreamType(stream: String): Int {
        return when (stream.lowercase()) {
            "ring", "ringer" -> android.media.AudioManager.STREAM_RING
            "alarm" -> android.media.AudioManager.STREAM_ALARM
            "notification", "notifications" -> android.media.AudioManager.STREAM_NOTIFICATION
            "call", "voice", "voice_call" -> android.media.AudioManager.STREAM_VOICE_CALL
            else -> android.media.AudioManager.STREAM_MUSIC
        }
    }

    private fun queryBatteryStatus(): Map<String, Any?> {
        return try {
            val intentFilter = android.content.IntentFilter(Intent.ACTION_BATTERY_CHANGED)
            val batteryStatus = registerReceiver(null, intentFilter)
            val level = batteryStatus?.getIntExtra(android.os.BatteryManager.EXTRA_LEVEL, -1) ?: -1
            val scale = batteryStatus?.getIntExtra(android.os.BatteryManager.EXTRA_SCALE, 100) ?: 100
            val pct = if (level >= 0 && scale > 0) (level * 100) / scale else -1
            val statusInt = batteryStatus?.getIntExtra(android.os.BatteryManager.EXTRA_STATUS, -1) ?: -1
            val isCharging = statusInt == android.os.BatteryManager.BATTERY_STATUS_CHARGING ||
                statusInt == android.os.BatteryManager.BATTERY_STATUS_FULL
            val plugged = batteryStatus?.getIntExtra(android.os.BatteryManager.EXTRA_PLUGGED, 0) ?: 0
            val powerSource = when (plugged) {
                android.os.BatteryManager.BATTERY_PLUGGED_AC -> "ac"
                android.os.BatteryManager.BATTERY_PLUGGED_USB -> "usb"
                android.os.BatteryManager.BATTERY_PLUGGED_WIRELESS -> "wireless"
                else -> "battery"
            }
            val tempTenths = batteryStatus?.getIntExtra(android.os.BatteryManager.EXTRA_TEMPERATURE, 0) ?: 0
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            mapOf(
                "status" to "done",
                "percentage" to pct,
                "is_charging" to isCharging,
                "power_source" to powerSource,
                "temperature_c" to (tempTenths / 10.0),
                "power_saver_enabled" to powerManager.isPowerSaveMode,
                "platform" to "android"
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to query battery"))
        }
    }

    private fun queryStorageAndMemoryInfo(): Map<String, Any?> {
        return try {
            val stat = android.os.StatFs(android.os.Environment.getDataDirectory().path)
            val totalBytes = stat.blockSizeLong * stat.blockCountLong
            val availableBytes = stat.blockSizeLong * stat.availableBlocksLong
            val usedBytes = totalBytes - availableBytes
            val usedPct = if (totalBytes > 0) ((usedBytes * 100.0) / totalBytes) else 0.0

            val activityManager = getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager
            val memInfo = android.app.ActivityManager.MemoryInfo()
            activityManager.getMemoryInfo(memInfo)

            mapOf(
                "status" to "done",
                "storage_total_gb" to (Math.round((totalBytes / 1073741824.0) * 100.0) / 100.0),
                "storage_available_gb" to (Math.round((availableBytes / 1073741824.0) * 100.0) / 100.0),
                "storage_used_percent" to (Math.round(usedPct * 10.0) / 10.0),
                "ram_total_mb" to (memInfo.totalMem / 1048576L),
                "ram_available_mb" to (memInfo.availMem / 1048576L),
                "low_memory" to memInfo.lowMemory,
                "platform" to "android"
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to read storage info"))
        }
    }

    private fun queryVolumeInfo(stream: String): Map<String, Any?> {
        return try {
            val audio = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            val streamType = resolveAudioStreamType(stream)
            val current = audio.getStreamVolume(streamType)
            val max = audio.getStreamMaxVolume(streamType).coerceAtLeast(1)
            val pct = ((current * 100.0) / max).toInt()
            val isMuted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                audio.isStreamMute(streamType)
            } else {
                current == 0
            }
            val ringerMode = when (audio.ringerMode) {
                android.media.AudioManager.RINGER_MODE_SILENT -> "silent"
                android.media.AudioManager.RINGER_MODE_VIBRATE -> "vibrate"
                else -> "normal"
            }
            mapOf(
                "status" to "done",
                "stream" to stream,
                "level_percent" to pct,
                "raw_volume" to current,
                "max_volume" to max,
                "is_muted" to isMuted,
                "ringer_mode" to ringerMode
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to query volume"))
        }
    }

    private fun adjustDeviceVolume(stream: String, levelPct: Int?, action: String?): Map<String, Any?> {
        return try {
            val audio = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            val streamType = resolveAudioStreamType(stream)
            val max = audio.getStreamMaxVolume(streamType).coerceAtLeast(1)
            val previousRaw = audio.getStreamVolume(streamType)
            val previousPct = ((previousRaw * 100.0) / max).toInt()

            when (action?.lowercase()) {
                "up", "raise", "increase" ->
                    audio.adjustStreamVolume(streamType, android.media.AudioManager.ADJUST_RAISE, 0)
                "down", "lower", "decrease" ->
                    audio.adjustStreamVolume(streamType, android.media.AudioManager.ADJUST_LOWER, 0)
                "mute" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    audio.adjustStreamVolume(streamType, android.media.AudioManager.ADJUST_MUTE, 0)
                } else {
                    audio.setStreamVolume(streamType, 0, 0)
                }
                "unmute" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    audio.adjustStreamVolume(streamType, android.media.AudioManager.ADJUST_UNMUTE, 0)
                }
                else -> if (levelPct != null) {
                    val clamped = levelPct.coerceIn(0, 100)
                    val targetRaw = Math.round((clamped / 100.0) * max).toInt()
                    audio.setStreamVolume(streamType, targetRaw, 0)
                }
            }

            val updatedRaw = audio.getStreamVolume(streamType)
            val updatedPct = ((updatedRaw * 100.0) / max).toInt()
            mapOf(
                "status" to "done",
                "stream" to stream,
                "previous_level_percent" to previousPct,
                "level_percent" to updatedPct
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to adjust volume"))
        }
    }

    private fun updateRingerMode(mode: String): Map<String, Any?> {
        return try {
            val audio = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            val notifManager = getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
            val normalized = mode.lowercase()
            if ((normalized == "silent" || normalized == "dnd") &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
                !notifManager.isNotificationPolicyAccessGranted
            ) {
                val intent = Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                }
                startActivity(intent)
                return mapOf(
                    "status" to "permission_required",
                    "message" to "Do Not Disturb policy access required; opened system settings."
                )
            }
            audio.ringerMode = when (normalized) {
                "silent", "dnd" -> android.media.AudioManager.RINGER_MODE_SILENT
                "vibrate" -> android.media.AudioManager.RINGER_MODE_VIBRATE
                else -> android.media.AudioManager.RINGER_MODE_NORMAL
            }
            mapOf("status" to "done", "ringer_mode" to normalized)
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to set ringer mode"))
        }
    }

    private fun dispatchMediaControl(command: String): Map<String, Any?> {
        return try {
            val audio = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            val keyCode = when (command.lowercase()) {
                "play" -> android.view.KeyEvent.KEYCODE_MEDIA_PLAY
                "pause" -> android.view.KeyEvent.KEYCODE_MEDIA_PAUSE
                "next", "skip" -> android.view.KeyEvent.KEYCODE_MEDIA_NEXT
                "previous", "prev" -> android.view.KeyEvent.KEYCODE_MEDIA_PREVIOUS
                "stop" -> android.view.KeyEvent.KEYCODE_MEDIA_STOP
                else -> android.view.KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
            }
            val now = android.os.SystemClock.uptimeMillis()
            audio.dispatchMediaKeyEvent(
                android.view.KeyEvent(now, now, android.view.KeyEvent.ACTION_DOWN, keyCode, 0)
            )
            audio.dispatchMediaKeyEvent(
                android.view.KeyEvent(now, now, android.view.KeyEvent.ACTION_UP, keyCode, 0)
            )
            mapOf("status" to "done", "command" to command)
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to control media"))
        }
    }

    private fun updateScreenBrightness(levelPct: Int?, auto: Boolean?): Map<String, Any?> {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !Settings.System.canWrite(this)) {
                val intent = Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS).apply {
                    data = Uri.parse("package:$packageName")
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                }
                startActivity(intent)
                return mapOf(
                    "status" to "permission_required",
                    "message" to "Modify System Settings permission required; opened permission screen."
                )
            }
            if (auto != null) {
                Settings.System.putInt(
                    contentResolver,
                    Settings.System.SCREEN_BRIGHTNESS_MODE,
                    if (auto) Settings.System.SCREEN_BRIGHTNESS_MODE_AUTOMATIC
                    else Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL
                )
            }
            if (levelPct != null) {
                val clamped = levelPct.coerceIn(0, 100)
                val raw = Math.round((clamped / 100.0) * 255.0).toInt().coerceIn(1, 255)
                Settings.System.putInt(
                    contentResolver,
                    Settings.System.SCREEN_BRIGHTNESS_MODE,
                    Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL
                )
                Settings.System.putInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS, raw)
            }
            mapOf("status" to "done", "level_percent" to levelPct, "auto" to auto)
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to update brightness"))
        }
    }

    private fun setTorchEnabled(enabled: Boolean): Map<String, Any?> {
        return try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                return mapOf("status" to "error", "error" to "Flashlight requires Android 6.0+")
            }
            val cameraManager = getSystemService(Context.CAMERA_SERVICE) as android.hardware.camera2.CameraManager
            val cameraId = cameraManager.cameraIdList.firstOrNull { id ->
                val chars = cameraManager.getCameraCharacteristics(id)
                chars.get(android.hardware.camera2.CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            } ?: return mapOf("status" to "error", "error" to "No camera flash hardware found")
            cameraManager.setTorchMode(cameraId, enabled)
            mapOf("status" to "done", "flashlight_enabled" to enabled)
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to toggle flashlight"))
        }
    }

    private fun scheduleAlarmIntent(
        hour: Int,
        minutes: Int,
        message: String?,
        skipUi: Boolean
    ): Map<String, Any?> {
        return try {
            val intent = Intent(android.provider.AlarmClock.ACTION_SET_ALARM).apply {
                putExtra(android.provider.AlarmClock.EXTRA_HOUR, hour.coerceIn(0, 23))
                putExtra(android.provider.AlarmClock.EXTRA_MINUTES, minutes.coerceIn(0, 59))
                if (!message.isNullOrBlank()) {
                    putExtra(android.provider.AlarmClock.EXTRA_MESSAGE, message)
                }
                putExtra(android.provider.AlarmClock.EXTRA_SKIP_UI, skipUi)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            startActivity(intent)
            mapOf(
                "status" to "done",
                "hour" to hour.coerceIn(0, 23),
                "minutes" to minutes.coerceIn(0, 59),
                "message" to message
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to set alarm"))
        }
    }

    private fun scheduleTimerIntent(
        seconds: Int,
        message: String?,
        skipUi: Boolean
    ): Map<String, Any?> {
        return try {
            val validSeconds = seconds.coerceAtLeast(1)
            val intent = Intent(android.provider.AlarmClock.ACTION_SET_TIMER).apply {
                putExtra(android.provider.AlarmClock.EXTRA_LENGTH, validSeconds)
                if (!message.isNullOrBlank()) {
                    putExtra(android.provider.AlarmClock.EXTRA_MESSAGE, message)
                }
                putExtra(android.provider.AlarmClock.EXTRA_SKIP_UI, skipUi)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            startActivity(intent)
            mapOf(
                "status" to "done",
                "duration_seconds" to validSeconds,
                "message" to message
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to start timer"))
        }
    }

    private fun insertCalendarEventIntent(
        title: String,
        description: String?,
        location: String?,
        beginMs: Long?,
        endMs: Long?,
        allDay: Boolean
    ): Map<String, Any?> {
        return try {
            val start = beginMs ?: (System.currentTimeMillis() + 3600_000L)
            val end = endMs ?: (start + 3600_000L)
            val intent = Intent(Intent.ACTION_INSERT).apply {
                data = android.provider.CalendarContract.Events.CONTENT_URI
                putExtra(android.provider.CalendarContract.Events.TITLE, title)
                if (!description.isNullOrBlank()) {
                    putExtra(android.provider.CalendarContract.Events.DESCRIPTION, description)
                }
                if (!location.isNullOrBlank()) {
                    putExtra(android.provider.CalendarContract.Events.EVENT_LOCATION, location)
                }
                putExtra(android.provider.CalendarContract.EXTRA_EVENT_BEGIN_TIME, start)
                putExtra(android.provider.CalendarContract.EXTRA_EVENT_END_TIME, end)
                putExtra(android.provider.CalendarContract.EXTRA_EVENT_ALL_DAY, allDay)
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            startActivity(intent)
            mapOf(
                "status" to "done",
                "title" to title,
                "start_epoch_ms" to start,
                "end_epoch_ms" to end
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to create calendar event"))
        }
    }

    private fun launchShareSheet(text: String, subject: String?): Map<String, Any?> {
        if (text.isBlank()) {
            return mapOf("status" to "error", "error" to "text is required to share")
        }
        return try {
            val sendIntent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, text)
                if (!subject.isNullOrBlank()) {
                    putExtra(Intent.EXTRA_SUBJECT, subject)
                }
            }
            val chooser = Intent.createChooser(sendIntent, subject ?: "Share via").apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            startActivity(chooser)
            mapOf("status" to "done", "shared_text" to text)
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to open share sheet"))
        }
    }

    private fun queryDeviceAdminSecurityStatus(): Map<String, Any?> {
        return try {
            val dpm = getSystemService(Context.DEVICE_POLICY_SERVICE) as android.app.admin.DevicePolicyManager
            val km = getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            val adminComponent = AssistantDeviceAdminReceiver.getComponentName(this)

            val isAdmin = dpm.isAdminActive(adminComponent)
            val isKeyguardLocked = km.isKeyguardLocked
            val isDeviceLocked = km.isDeviceLocked || isKeyguardLocked
            val isDeviceSecure = km.isDeviceSecure
            val isScreenAwake = pm.isInteractive

            val biometricStrongAvailable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val bm = getSystemService(android.hardware.biometrics.BiometricManager::class.java)
                bm?.canAuthenticate(
                    android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
                ) == android.hardware.biometrics.BiometricManager.BIOMETRIC_SUCCESS
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val bm = getSystemService(android.hardware.biometrics.BiometricManager::class.java)
                @Suppress("DEPRECATION")
                bm?.canAuthenticate() == android.hardware.biometrics.BiometricManager.BIOMETRIC_SUCCESS
            } else {
                false
            }

            val encCode = dpm.storageEncryptionStatus
            val encStatusLabel = when (encCode) {
                android.app.admin.DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE -> "active"
                android.app.admin.DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE_PER_USER -> "active_per_user"
                android.app.admin.DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE_DEFAULT_KEY -> "active_default_key"
                android.app.admin.DevicePolicyManager.ENCRYPTION_STATUS_INACTIVE -> "inactive"
                else -> "unsupported"
            }
            val isEncrypted = encCode == android.app.admin.DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE ||
                encCode == android.app.admin.DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE_PER_USER ||
                encCode == android.app.admin.DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE_DEFAULT_KEY

            val secState = AssistantDeviceAdminReceiver.getSecurityState(this)
            val warnings = mutableListOf<String>()
            if (!isDeviceSecure) {
                warnings.add(
                    "OS screen lock (PIN, Pattern, Password, or Biometrics) is not configured. " +
                        "Assistant unlock refuses unauthenticated swipe-only screens."
                )
            }
            if (!isEncrypted) {
                warnings.add("Device storage encryption is not active.")
            }
            if (secState.unlockFrozen) {
                warnings.add(
                    "Assistant unlock is frozen after ${secState.failedAttempts} failed passcode attempts. " +
                        "Unlock manually on the device to clear."
                )
            }

            mapOf(
                "status" to "done",
                "platform" to "android",
                "is_device_admin_active" to isAdmin,
                "is_device_locked" to isDeviceLocked,
                "is_keyguard_locked" to isKeyguardLocked,
                "is_device_secure" to isDeviceSecure,
                "is_screen_awake" to isScreenAwake,
                "biometric_strong_available" to biometricStrongAvailable,
                "storage_encrypted" to isEncrypted,
                "storage_encryption_status" to encStatusLabel,
                "failed_unlock_attempts" to secState.failedAttempts,
                "max_failed_attempts_before_freeze" to AssistantDeviceAdminReceiver.MAX_FAILED_ATTEMPTS,
                "unlock_security_frozen" to secState.unlockFrozen,
                "assistant_unlock_enabled" to secState.assistantUnlockAllowed,
                "bouncer_accessibility_blocked" to true,
                "least_privilege_policies" to listOf("force-lock", "watch-login", "encrypted-storage"),
                "security_warnings" to warnings
            )
        } catch (e: Exception) {
            mapOf("status" to "error", "error" to (e.message ?: "Failed to query Device Admin status"))
        }
    }

    private fun setTemporaryLockscreenWake(enabled: Boolean) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(enabled)
                setTurnScreenOn(enabled)
            } else {
                @Suppress("DEPRECATION")
                if (enabled) {
                    window.addFlags(
                        android.view.WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                            android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                    )
                } else {
                    window.clearFlags(
                        android.view.WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                            android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
                    )
                }
            }
        } catch (_: Exception) {}
    }

    private fun performSecureDeviceUnlock(result: MethodChannel.Result) {
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? android.app.KeyguardManager
        if (km == null) {
            result.success(mapOf("status" to "error", "error" to "KeyguardManager unavailable"))
            return
        }

        val secState = AssistantDeviceAdminReceiver.getSecurityState(this)
        if (!secState.assistantUnlockAllowed) {
            result.success(
                mapOf(
                    "status" to "disabled_by_policy",
                    "is_device_locked" to (km.isDeviceLocked || km.isKeyguardLocked),
                    "error" to "Assistant unlock requests are disabled in Privacy Shield."
                )
            )
            return
        }

        if (secState.unlockFrozen) {
            result.success(
                mapOf(
                    "status" to "security_freeze",
                    "is_device_locked" to true,
                    "unlock_security_frozen" to true,
                    "failed_unlock_attempts" to secState.failedAttempts,
                    "error" to "Assistant unlock is frozen after ${secState.failedAttempts} failed unlock attempts. " +
                        "Unlock manually on the device first."
                )
            )
            return
        }

        val isSecure = km.isDeviceSecure
        if (!isSecure) {
            result.success(
                mapOf(
                    "status" to "insecure_keyguard_refused",
                    "is_device_secure" to false,
                    "is_device_locked" to km.isKeyguardLocked,
                    "error" to "Refusing assistant unlock because no secure OS screen lock (PIN, Pattern, " +
                        "Password, or Biometric) is configured."
                )
            )
            return
        }

        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        if (pm != null && !pm.isInteractive) {
            try {
                @Suppress("DEPRECATION")
                val wl = pm.newWakeLock(
                    PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                    "zen_ai:secure_keyguard_wake"
                )
                wl.acquire(10_000L)
            } catch (_: Exception) {}
        }

        if (!km.isKeyguardLocked && !km.isDeviceLocked) {
            result.success(
                mapOf(
                    "status" to "already_unlocked",
                    "is_device_locked" to false,
                    "is_device_secure" to true
                )
            )
            return
        }

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.success(
                mapOf(
                    "status" to "error",
                    "is_device_locked" to true,
                    "error" to "Secure OS keyguard dismissal requires Android 8.0+ (API 26+)."
                )
            )
            return
        }

        setTemporaryLockscreenWake(true)
        val completed = java.util.concurrent.atomic.AtomicBoolean(false)
        val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

        val finishOnce: (Map<String, Any?>) -> Unit = { payload ->
            if (completed.compareAndSet(false, true)) {
                runOnUiThread {
                    setTemporaryLockscreenWake(false)
                    result.success(payload)
                }
            }
        }

        mainHandler.postDelayed({
            finishOnce(
                mapOf(
                    "status" to "timeout",
                    "is_device_locked" to (km.isDeviceLocked || km.isKeyguardLocked),
                    "message" to "Timed out waiting for OS Biometric / Extend Unlock confirmation."
                )
            )
        }, 30_000L)

        km.requestDismissKeyguard(
            this@MainActivity,
            object : android.app.KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    AssistantDeviceAdminReceiver.recordOwnerUnlockSuccess(this@MainActivity)
                    finishOnce(
                        mapOf(
                            "status" to "unlocked",
                            "method" to "os_keyguard_dismiss",
                            "is_device_locked" to false,
                            "is_device_secure" to true,
                            "message" to "Device unlocked securely via OS Biometric / Extend Unlock."
                        )
                    )
                }

                override fun onDismissCancelled() {
                    finishOnce(
                        mapOf(
                            "status" to "cancelled",
                            "is_device_locked" to true,
                            "message" to "Device unlock prompt was cancelled on the lockscreen."
                        )
                    )
                }

                override fun onDismissError() {
                    finishOnce(
                        mapOf(
                            "status" to "error",
                            "is_device_locked" to true,
                            "error" to "OS Keyguard dismissal encountered an error."
                        )
                    )
                }
            }
        )
    }

    private fun verifyOwnerBiometricOrCredential(reason: String, callback: (Boolean) -> Unit) {
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? android.app.KeyguardManager
        if (km == null || !km.isDeviceSecure) {
            callback(false)
            return
        }

        val done = java.util.concurrent.atomic.AtomicBoolean(false)
        val finishOnce: (Boolean) -> Unit = { ok ->
            if (done.compareAndSet(false, true)) {
                runOnUiThread { callback(ok) }
            }
        }

        val launchFallbackCredential = {
            try {
                @Suppress("DEPRECATION")
                val intent = km.createConfirmDeviceCredentialIntent("Zen Security Verification", reason)
                if (intent != null) {
                    pendingCredentialCallback = finishOnce
                    @Suppress("DEPRECATION")
                    startActivityForResult(intent, REQUEST_CONFIRM_CREDENTIAL)
                } else {
                    finishOnce(false)
                }
            } catch (_: Exception) {
                finishOnce(false)
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                val builder = android.hardware.biometrics.BiometricPrompt.Builder(this)
                    .setTitle("Zen Security Verification")
                    .setSubtitle(reason)

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    builder.setAllowedAuthenticators(
                        android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG or
                            android.hardware.biometrics.BiometricManager.Authenticators.DEVICE_CREDENTIAL
                    )
                } else if (Build.VERSION.SDK_INT == Build.VERSION_CODES.Q) {
                    @Suppress("DEPRECATION")
                    builder.setDeviceCredentialAllowed(true)
                } else {
                    builder.setNegativeButton("Use PIN", mainExecutor) { _, _ ->
                        launchFallbackCredential()
                    }
                }

                val prompt = builder.build()
                prompt.authenticate(
                    android.os.CancellationSignal(),
                    mainExecutor,
                    object : android.hardware.biometrics.BiometricPrompt.AuthenticationCallback() {
                        override fun onAuthenticationSucceeded(
                            res: android.hardware.biometrics.BiometricPrompt.AuthenticationResult?
                        ) {
                            AssistantDeviceAdminReceiver.recordOwnerUnlockSuccess(this@MainActivity)
                            finishOnce(true)
                        }

                        override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                            finishOnce(false)
                        }
                    }
                )
                return
            } catch (_: Exception) {
                launchFallbackCredential()
                return
            }
        }

        launchFallbackCredential()
    }

    /**
     * Queries LauncherApps shortcuts (dynamic, manifest, pinned) for Tier-1 <50ms execution.
     */
    private fun queryLauncherShortcuts(targetPackage: String?): List<Map<String, Any?>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N_MR1) return emptyList()
        return try {
            val launcherApps = getSystemService(Context.LAUNCHER_APPS_SERVICE)
                as? android.content.pm.LauncherApps ?: return emptyList()
            if (!launcherApps.hasShortcutHostPermission()) return emptyList()

            val query = android.content.pm.LauncherApps.ShortcutQuery().apply {
                setQueryFlags(
                    android.content.pm.LauncherApps.ShortcutQuery.FLAG_MATCH_DYNAMIC or
                        android.content.pm.LauncherApps.ShortcutQuery.FLAG_MATCH_MANIFEST or
                        android.content.pm.LauncherApps.ShortcutQuery.FLAG_MATCH_PINNED
                )
                if (!targetPackage.isNullOrBlank()) {
                    setPackage(targetPackage)
                }
            }
            val shortcuts = launcherApps.getShortcuts(query, android.os.Process.myUserHandle())
                ?: return emptyList()
            shortcuts.take(50).map { info ->
                mapOf(
                    "packageName" to info.`package`,
                    "shortcutId" to info.id,
                    "shortLabel" to (info.shortLabel?.toString() ?: ""),
                    "longLabel" to (info.longLabel?.toString() ?: ""),
                    "enabled" to info.isEnabled
                )
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun startLauncherShortcut(targetPackage: String, shortcutId: String): Map<String, Any?> {
        if (targetPackage.isBlank() || shortcutId.isBlank()) {
            return mapOf("status" to "error", "error" to "packageName and shortcutId are required.")
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N_MR1) {
            return mapOf("status" to "unsupported", "error" to "LauncherApps shortcuts require API 25+.")
        }
        return try {
            val launcherApps = getSystemService(Context.LAUNCHER_APPS_SERVICE)
                as? android.content.pm.LauncherApps
                ?: return mapOf("status" to "error", "error" to "LauncherApps service unavailable.")
            launcherApps.startShortcut(
                targetPackage,
                shortcutId,
                null,
                null,
                android.os.Process.myUserHandle()
            )
            mapOf(
                "status" to "done",
                "tier" to "launcher_shortcut",
                "package_name" to targetPackage,
                "shortcut_id" to shortcutId
            )
        } catch (e: Exception) {
            mapOf(
                "status" to "error",
                "error" to (e.message ?: "Shortcut launch requires default launcher/assistant host permission.")
            )
        }
    }

    /**
     * Dynamically scans installed apps for AutofillService, SMS Retriever receivers,
     * and authenticator/vault capabilities to augment SensitiveAppGuard heuristics.
     */
    private fun discoverDynamicSensitivePackages(): List<String> {
        val detected = LinkedHashSet<String>()
        try {
            val pm = packageManager
            // 1. Apps declaring android.service.autofill.AutofillService (password managers / vaults)
            val autofillServices = pm.queryIntentServices(
                Intent("android.service.autofill.AutofillService"),
                android.content.pm.PackageManager.GET_META_DATA
            )
            for (ri in autofillServices) {
                val pkg = ri.serviceInfo?.packageName?.lowercase() ?: continue
                if (pkg != packageName.lowercase() && !pkg.startsWith("com.google.android.gms")) {
                    detected.add(pkg)
                }
            }

            // 2. Apps listening for SMS_RETRIEVED OTP broadcasts paired with biometric auth
            val smsRetrieverReceivers = pm.queryBroadcastReceivers(
                Intent("com.google.android.gms.auth.api.phone.SMS_RETRIEVED"),
                0
            )
            val smsOtpCandidates = smsRetrieverReceivers
                .mapNotNull { it.activityInfo?.packageName?.lowercase() }
                .toSet()

            val installed = pm.getInstalledPackages(android.content.pm.PackageManager.GET_PERMISSIONS)
            for (pkgInfo in installed) {
                val pkg = pkgInfo.packageName?.lowercase() ?: continue
                if (pkg == packageName.lowercase() ||
                    pkg.startsWith("com.android.") ||
                    pkg.startsWith("android") ||
                    pkg.startsWith("com.google.android.gms")
                ) {
                    continue
                }
                val perms = pkgInfo.requestedPermissions?.toSet() ?: emptySet()
                val usesBiometric = perms.contains(android.Manifest.permission.USE_BIOMETRIC) ||
                    perms.contains("android.permission.USE_FINGERPRINT")

                val financeOrVaultName = pkg.contains("bank") ||
                    pkg.contains("wallet") ||
                    pkg.contains("vault") ||
                    pkg.contains("authenticator") ||
                    pkg.contains("passkey") ||
                    pkg.contains("mpesa") ||
                    pkg.contains("fintech")

                if (financeOrVaultName || (usesBiometric && smsOtpCandidates.contains(pkg) &&
                        (pkg.contains("pay") || pkg.contains("cash") || pkg.contains("money") ||
                            pkg.contains("credit") || pkg.contains("finance")))
                ) {
                    detected.add(pkg)
                }
            }
        } catch (_: Exception) {}
        return detected.toList()
    }
}
