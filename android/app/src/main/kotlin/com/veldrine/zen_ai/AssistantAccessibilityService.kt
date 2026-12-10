package com.veldrine.zen_ai

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityButtonController
import android.accessibilityservice.AccessibilityServiceInfo
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.telephony.TelephonyManager
import android.view.KeyEvent
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

class AssistantAccessibilityService : AccessibilityService() {

    companion object {
        var instance: AssistantAccessibilityService? = null
            private set

        const val MIN_SCREENSHOT_INTERVAL_MS = 1000L

        // Built-in blacklist of sensitive packages (SIM Toolkit, Banking, Mobile Money, 2FA)
        private val protectedPackages = setOf(
            "com.android.stk",
            "com.android.stk2",
            "com.mediatek.stk",
            "com.qualcomm.qti.uim",
            "com.samsung.android.app.telephonyui.stk",
            "ke.co.safaricom.mpesa",
            "com.safaricom.mpesa.lifestyle",
            "com.airtel.africa.airtelmoney",
            "com.mtn.mymtn",
            "com.chase.sig.android",
            "com.infonow.bofa",
            "com.wf.wellsfargomobile",
            "com.revolut.revolut",
            "co.monzo",
            "com.paypal.android.p2pmobile",
            "com.squareup.cash",
            "io.metamask",
            "com.coinbase.android",
            "com.wallet.crypto.trustapp",
            "com.onepassword.android",
            "com.x8bit.bitwarden",
            "com.lastpass.lpandroid",
            "com.dashlane",
            "proton.android.pass",
            "com.google.android.apps.authenticator2",
            "com.authy.authy",
            "com.azure.authenticator",
            "org.fedorahosted.freeotp"
        )

        private val sharedCustomProtected = ConcurrentHashMap.newKeySet<String>()
        private val sharedDynamicHeuristicProtected = ConcurrentHashMap.newKeySet<String>()

        fun setCustomProtectedPackagesStatic(packages: List<String>) {
            sharedCustomProtected.clear()
            sharedCustomProtected.addAll(packages.map { it.lowercase().trim() }.filter { it.isNotEmpty() })
        }

        fun setDynamicHeuristicPackagesStatic(packages: List<String>) {
            sharedDynamicHeuristicProtected.clear()
            sharedDynamicHeuristicProtected.addAll(
                packages.map { it.lowercase().trim() }.filter { it.isNotEmpty() }
            )
        }

        fun isPackageProtectedStatic(packageName: String?): Boolean {
            if (packageName.isNullOrBlank()) return false
            val lower = packageName.lowercase().trim()
            if (lower.contains(".stk") || lower.endsWith(".stk") || lower.contains("simtoolkit")) {
                return true
            }
            return protectedPackages.contains(lower) ||
                sharedCustomProtected.contains(lower) ||
                sharedDynamicHeuristicProtected.contains(lower)
        }

        private const val PREFS_NAME = "assistant_prefs"
        private const val PREF_VOLUME_SHORTCUT = "volume_shortcut_enabled"
        private const val VOLUME_DOUBLE_TAP_MS = 500L

        /** Whether the double-tap Volume Down voice shortcut is enabled. */
        @Volatile
        var volumeShortcutEnabled: Boolean = false

        fun isVolumeShortcutEnabled(context: Context): Boolean {
            return context
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getBoolean(PREF_VOLUME_SHORTCUT, false)
        }

        fun setVolumeShortcutEnabled(context: Context, enabled: Boolean) {
            context
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(PREF_VOLUME_SHORTCUT, enabled)
                .apply()
            volumeShortcutEnabled = enabled
        }
    }

    @Volatile
    var activePackageName: String? = null
        private set

    @Volatile
    var lastContentChangeAtMs: Long = 0L
        private set

    @Volatile
    private var lastScreenshotAtMs: Long = 0L

    var onWindowStateChangedListener: ((packageName: String, isProtected: Boolean) -> Unit)? = null

    private val screenshotExecutor = Executors.newSingleThreadExecutor()
    private val settlingExecutor = Executors.newSingleThreadExecutor()
    private val accessibilityButtonCallback =
        object : AccessibilityButtonController.AccessibilityButtonCallback() {
            override fun onClicked(controller: AccessibilityButtonController) {
                triggerVoiceToggle()
            }
        }

    @Volatile
    private var lastVolumeDownUpAtMs: Long = 0L

    fun updateCustomProtectedPackages(packages: List<String>) {
        setCustomProtectedPackagesStatic(packages)
    }

    fun updateDynamicHeuristicPackages(packages: List<String>) {
        setDynamicHeuristicPackagesStatic(packages)
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        volumeShortcutEnabled = isVolumeShortcutEnabled(this)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                val info = serviceInfo ?: AccessibilityServiceInfo()
                // Request the system accessibility button and key events for
                // the one-handed voice shortcuts.
                info.flags = info.flags or
                    AccessibilityServiceInfo.FLAG_REQUEST_FILTER_KEY_EVENTS or
                    AccessibilityServiceInfo.FLAG_REQUEST_ACCESSIBILITY_BUTTON
                serviceInfo = info
            } catch (_: Exception) {}
            try {
                accessibilityButtonController.registerAccessibilityButtonCallback(
                    accessibilityButtonCallback
                )
            } catch (_: Exception) {}
        }
    }

    // Toggles assistant voice listening without bringing the app to the
    // foreground. Used by the accessibility button and Volume Down shortcut.
    private fun triggerVoiceToggle() {
        val svc = AssistantForegroundService.instance
        if (svc != null) {
            // Service is alive — call toggleListening() directly (no IPC needed).
            svc.toggleListening()
        } else {
            // Service not running yet — start it with the toggle action.
            val intent = Intent(this, AssistantForegroundService::class.java).apply {
                action = AssistantForegroundService.ACTION_TOGGLE_VOICE
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        }
    }

    override fun onKeyEvent(event: KeyEvent?): Boolean {
        if (event == null || event.keyCode != KeyEvent.KEYCODE_VOLUME_DOWN) {
            return false
        }
        if (!volumeShortcutEnabled) return false

        when (event.action) {
            KeyEvent.ACTION_DOWN -> {
                // Ignore auto-repeat from holding the key; only fresh presses
                // count toward the double-tap.
                if (event.repeatCount != 0) return false
                val now = SystemClock.uptimeMillis()
                if (now - lastVolumeDownUpAtMs < VOLUME_DOUBLE_TAP_MS) {
                    lastVolumeDownUpAtMs = 0L
                    triggerVoiceToggle()
                    // Consume the second press so the volume doesn't drop twice.
                    return true
                }
                return false
            }
            KeyEvent.ACTION_UP -> {
                lastVolumeDownUpAtMs = SystemClock.uptimeMillis()
                return false
            }
        }
        return false
    }

    override fun onDestroy() {
        super.onDestroy()
        try {
            screenshotExecutor.shutdown()
            settlingExecutor.shutdown()
        } catch (_: Exception) {}
        if (instance == this) {
            instance = null
        }
    }

    override fun onInterrupt() {
        // Handle accessibility interruption
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return

        when (event.eventType) {
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                lastContentChangeAtMs = System.currentTimeMillis()
                val pkg = event.packageName?.toString() ?: return
                activePackageName = pkg

                val isProtected = isPackageProtected(pkg)
                onWindowStateChangedListener?.invoke(pkg, isProtected)
            }
            AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED -> {
                lastContentChangeAtMs = System.currentTimeMillis()
                val pkg = event.packageName?.toString()
                if (!pkg.isNullOrBlank() && activePackageName == null) {
                    activePackageName = pkg
                }
            }
        }
    }

    fun isPackageProtected(packageName: String): Boolean {
        return isPackageProtectedStatic(packageName)
    }

    /**
     * Returns true whenever the OS Keyguard / Lockscreen Bouncer or a system
     * Biometric / ConfirmDeviceCredential prompt is active. All Accessibility
     * inspection, screenshots, taps, swipes, and text injection are hard-blocked
     * while locked so prompts or scripts can never interact with PIN pads or
     * scrape lockscreen notifications.
     */
    fun isKeyguardOrCredentialPromptActive(): Boolean {
        val km = getSystemService(android.content.Context.KEYGUARD_SERVICE) as? android.app.KeyguardManager
        if (km != null && (km.isKeyguardLocked || km.isDeviceLocked)) {
            return true
        }
        val pkg = (rootInActiveWindow?.packageName?.toString() ?: activePackageName ?: "").lowercase()
        if (pkg == "com.android.keyguard" || pkg.contains("biometrics")) {
            return true
        }
        return false
    }

    private fun isCurrentPackageProtected(): Boolean {
        if (isKeyguardOrCredentialPromptActive()) {
            return true
        }
        val rootPkg = rootInActiveWindow?.packageName?.toString()
        if (rootPkg != null && isPackageProtected(rootPkg)) {
            return true
        }
        val pkg = activePackageName
        return pkg != null && isPackageProtected(pkg)
    }

    /**
     * Computes a compact structural hash of the current window hierarchy so
     * ToolDispatcher can assert post-action UI state transitions.
     */
    fun computeWindowHierarchyHash(): String {
        if (isCurrentPackageProtected()) {
            return "protected"
        }
        val elements = dumpWindowHierarchy()
        var hash = 17
        for (el in elements) {
            hash = 31 * hash + (el["className"]?.hashCode() ?: 0)
            hash = 31 * hash + (el["text"]?.hashCode() ?: 0)
            hash = 31 * hash + (el["contentDescription"]?.hashCode() ?: 0)
            hash = 31 * hash + (el["bounds"]?.hashCode() ?: 0)
        }
        return "${elements.size}:${Integer.toHexString(hash)}"
    }

    /**
     * Debounces TYPE_WINDOW_CONTENT_CHANGED events until a quiet window of
     * [quietWindowMs] (default 200ms) is observed or [maxWaitMs] elapses.
     */
    fun waitForUiSettled(
        quietWindowMs: Long = 200L,
        maxWaitMs: Long = 1500L,
        callback: (Map<String, Any?>) -> Unit
    ) {
        settlingExecutor.execute {
            val startedAt = System.currentTimeMillis()
            var settled = false
            while (System.currentTimeMillis() - startedAt < maxWaitMs) {
                val sinceLastChange = System.currentTimeMillis() - lastContentChangeAtMs
                if (sinceLastChange >= quietWindowMs) {
                    settled = true
                    break
                }
                try {
                    Thread.sleep(40L)
                } catch (_: InterruptedException) {
                    break
                }
            }
            val waited = System.currentTimeMillis() - startedAt
            callback(
                mapOf(
                    "settled" to settled,
                    "waited_ms" to waited,
                    "active_package" to activePackageName,
                    "ui_tree_hash" to computeWindowHierarchyHash()
                )
            )
        }
    }

    /**
     * Detects system modal interrupts: runtime permission controller, low-battery
     * dialogs, or incoming/ongoing phone calls so active CUA loops can pause cleanly.
     */
    fun getSystemInterruptState(): Map<String, Any?> {
        val pkg = (rootInActiveWindow?.packageName?.toString() ?: activePackageName ?: "").lowercase()
        val isPermissionController = pkg.contains("permissioncontroller") ||
            pkg == "com.android.packageinstaller" ||
            pkg == "com.google.android.packageinstaller"

        var callStateName = "idle"
        var hasCallInterrupt = false
        try {
            if (checkSelfPermission(android.Manifest.permission.READ_PHONE_STATE) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
            ) {
                val tm = getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
                @Suppress("DEPRECATION")
                val state = tm?.callState ?: TelephonyManager.CALL_STATE_IDLE
                if (state == TelephonyManager.CALL_STATE_RINGING) {
                    callStateName = "ringing"
                    hasCallInterrupt = true
                } else if (state == TelephonyManager.CALL_STATE_OFFHOOK) {
                    callStateName = "offhook"
                }
            }
        } catch (_: Exception) {}

        var isLowBatteryModal = false
        if (pkg == "com.android.systemui") {
            val root = rootInActiveWindow
            if (root != null) {
                val matches = root.findAccessibilityNodeInfosByText("battery")
                if (matches.any {
                        val txt = it.text?.toString()?.lowercase() ?: ""
                        txt.contains("low battery") || txt.contains("battery saver")
                    }
                ) {
                    isLowBatteryModal = true
                }
            }
        }

        val interrupted = isPermissionController || hasCallInterrupt || isLowBatteryModal
        val interruptType = when {
            hasCallInterrupt -> "incoming_call"
            isPermissionController -> "permission_controller"
            isLowBatteryModal -> "low_battery_dialog"
            else -> "none"
        }

        return mapOf(
            "interrupted" to interrupted,
            "interrupt_type" to interruptType,
            "active_package" to pkg,
            "call_state" to callStateName,
            "is_permission_dialog" to isPermissionController,
            "is_low_battery_dialog" to isLowBatteryModal
        )
    }

    /**
     * Auto-resolves a runtime PermissionController modal when explicitly authorized.
     */
    fun resolveRuntimePermissionModal(allow: Boolean): Boolean {
        val pkg = (rootInActiveWindow?.packageName?.toString() ?: activePackageName ?: "").lowercase()
        if (!pkg.contains("permissioncontroller") && !pkg.contains("packageinstaller")) {
            return false
        }
        val candidateIds = if (allow) {
            listOf(
                "com.android.permissioncontroller:id/permission_allow_foreground_only_button",
                "com.android.permissioncontroller:id/permission_allow_button",
                "com.android.permissioncontroller:id/permission_allow_one_time_button"
            )
        } else {
            listOf(
                "com.android.permissioncontroller:id/permission_deny_button",
                "com.android.permissioncontroller:id/permission_deny_and_dont_ask_again_button"
            )
        }
        for (id in candidateIds) {
            if (clickByText("", id)) return true
        }
        val fallbackLabels = if (allow) {
            listOf("While using the app", "Allow", "Only this time")
        } else {
            listOf("Don't allow", "Deny")
        }
        for (label in fallbackLabels) {
            if (clickByText(label, null)) return true
        }
        return false
    }

    /**
     * Finds and clicks a UI element by visible text or resource ID
     */
    fun clickByText(text: String, viewId: String? = null): Boolean {
        if (isCurrentPackageProtected()) {
            return false // Guarded against protected apps
        }
        val root = rootInActiveWindow ?: return false
        val nodes = if (!viewId.isNullOrBlank()) {
            root.findAccessibilityNodeInfosByViewId(viewId)
        } else {
            root.findAccessibilityNodeInfosByText(text)
        }
        for (node in nodes) {
            if (node.isClickable && node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                return true
            }
            // If the node itself is not clickable, try its parent
            var parent = node.parent
            while (parent != null) {
                if (parent.isClickable && parent.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                    return true
                }
                parent = parent.parent
            }
        }
        return false
    }

    /**
     * Injects a tap gesture at normalized or absolute coordinates
     */
    fun injectTap(x: Float, y: Float, callback: ((Boolean) -> Unit)? = null): Boolean {
        if (isCurrentPackageProtected()) {
            callback?.invoke(false)
            return false
        }

        val path = Path().apply {
            moveTo(x, y)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, 50)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()

        return dispatchGesture(gesture, object : GestureResultCallback() {
            override fun onCompleted(gestureDescription: GestureDescription?) {
                callback?.invoke(true)
            }
            override fun onCancelled(gestureDescription: GestureDescription?) {
                callback?.invoke(false)
            }
        }, null)
    }

    /**
     * Injects a swipe gesture from (startX, startY) to (endX, endY)
     */
    fun injectSwipe(startX: Float, startY: Float, endX: Float, endY: Float, durationMs: Long = 300): Boolean {
        if (isCurrentPackageProtected()) {
            return false
        }

        val path = Path().apply {
            moveTo(startX, startY)
            lineTo(endX, endY)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, durationMs)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()

        return dispatchGesture(gesture, null, null)
    }

    /**
     * Performs a system-level navigation action (Home, Back, Recents, Notifications)
     */
    fun performNavigation(action: Int): Boolean {
        if (isKeyguardOrCredentialPromptActive()) {
            return false
        }
        return performGlobalAction(action)
    }

    /**
     * Recursively dumps the non-sensitive semantic view hierarchy for LLM understanding
     */
    fun dumpWindowHierarchy(): List<Map<String, Any>> {
        if (isCurrentPackageProtected()) {
            return emptyList()
        }

        val root = rootInActiveWindow ?: return emptyList()
        val elements = mutableListOf<Map<String, Any>>()
        traverseNode(root, elements)
        return elements
    }

    private fun traverseNode(node: AccessibilityNodeInfo?, list: MutableList<Map<String, Any>>) {
        if (node == null) return

        val bounds = Rect()
        node.getBoundsInScreen(bounds)
        val viewId = node.viewIdResourceName

        // Sensitive password masking to prevent exfiltration
        if (node.isPassword) {
            val item = mutableMapOf<String, Any>(
                "className" to (node.className?.toString() ?: ""),
                "clickable" to node.isClickable,
                "isPassword" to true,
                "text" to "••••••••",
                "bounds" to mapOf(
                    "left" to bounds.left,
                    "top" to bounds.top,
                    "right" to bounds.right,
                    "bottom" to bounds.bottom
                )
            )
            if (viewId != null) item["id"] = viewId
            list.add(item)
            return
        }

        val text = node.text?.toString()
        val contentDesc = node.contentDescription?.toString()

        if (!text.isNullOrBlank() || !contentDesc.isNullOrBlank() || node.isClickable) {
            val item = mutableMapOf<String, Any>(
                "className" to (node.className?.toString() ?: ""),
                "clickable" to node.isClickable,
                "bounds" to mapOf(
                    "left" to bounds.left,
                    "top" to bounds.top,
                    "right" to bounds.right,
                    "bottom" to bounds.bottom
                )
            )
            if (!text.isNullOrBlank()) item["text"] = text
            if (!contentDesc.isNullOrBlank()) item["contentDescription"] = contentDesc
            if (viewId != null) item["id"] = viewId

            list.add(item)
        }

        for (i in 0 until node.childCount) {
            traverseNode(node.getChild(i), list)
        }
    }

    /**
     * Captures a JPEG screenshot via AccessibilityService.takeScreenshot (API 30+),
     * respecting MIN_SCREENSHOT_INTERVAL_MS and performing synchronous pre-encode
     * zero-leak blacking out if a protected app enters focus mid-capture.
     */
    fun takeScreenCapture(callback: (ByteArray?) -> Unit) {
        if (isCurrentPackageProtected()) {
            callback(null)
            return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            screenshotExecutor.execute {
                val elapsed = System.currentTimeMillis() - lastScreenshotAtMs
                if (elapsed in 0 until MIN_SCREENSHOT_INTERVAL_MS) {
                    try {
                        Thread.sleep(MIN_SCREENSHOT_INTERVAL_MS - elapsed)
                    } catch (_: InterruptedException) {}
                }
                if (isCurrentPackageProtected()) {
                    callback(null)
                    return@execute
                }
                lastScreenshotAtMs = System.currentTimeMillis()
                takeScreenshot(Display.DEFAULT_DISPLAY, screenshotExecutor, object : TakeScreenshotCallback {
                    override fun onSuccess(screenshot: ScreenshotResult) {
                        try {
                            val hardwareBuffer = screenshot.hardwareBuffer
                            val colorSpace = screenshot.colorSpace
                            val bitmap = Bitmap.wrapHardwareBuffer(hardwareBuffer, colorSpace)
                                ?.copy(Bitmap.Config.ARGB_8888, true)
                            hardwareBuffer.close()

                            if (bitmap != null) {
                                // Pre-Encode Zero-Leak Check: wipe raw pixel buffer BEFORE JPEG encode
                                if (isCurrentPackageProtected()) {
                                    bitmap.eraseColor(Color.BLACK)
                                    bitmap.recycle()
                                    callback(null)
                                    return
                                }
                                val stream = ByteArrayOutputStream()
                                bitmap.compress(Bitmap.CompressFormat.JPEG, 80, stream)
                                val bytes = stream.toByteArray()
                                bitmap.recycle()
                                callback(bytes)
                            } else {
                                callback(null)
                            }
                        } catch (_: Exception) {
                            callback(null)
                        }
                    }

                    override fun onFailure(errorCode: Int) {
                        callback(null)
                    }
                })
            }
        } else {
            callback(null)
        }
    }

    /**
     * Captures a screenshot fused with FLAG_RETRIEVE_INTERACTIVE_WINDOWS node bounds
     * and renders numbered Set-of-Mark (SoM) tags (#1..#N) for unlabeled/canvas elements.
     */
    fun captureScreenWithSom(
        annotateAllInteractive: Boolean = false,
        callback: (Map<String, Any?>) -> Unit
    ) {
        if (isCurrentPackageProtected()) {
            callback(
                mapOf(
                    "status" to "protected",
                    "redacted" to true,
                    "active_package" to activePackageName,
                    "som_marks" to emptyList<Map<String, Any>>(),
                    "jpeg_bytes" to null
                )
            )
            return
        }

        // Collect interactive nodes across all interactive windows before/with screenshot
        val somMarks = collectInteractiveSomCandidates(annotateAllInteractive)
        val uiHash = computeWindowHierarchyHash()

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            callback(
                mapOf(
                    "status" to "hierarchy_only",
                    "redacted" to false,
                    "active_package" to activePackageName,
                    "ui_tree_hash" to uiHash,
                    "som_marks" to somMarks,
                    "jpeg_bytes" to null
                )
            )
            return
        }

        screenshotExecutor.execute {
            val elapsed = System.currentTimeMillis() - lastScreenshotAtMs
            if (elapsed in 0 until MIN_SCREENSHOT_INTERVAL_MS) {
                try {
                    Thread.sleep(MIN_SCREENSHOT_INTERVAL_MS - elapsed)
                } catch (_: InterruptedException) {}
            }
            if (isCurrentPackageProtected()) {
                callback(
                    mapOf(
                        "status" to "protected",
                        "redacted" to true,
                        "active_package" to activePackageName,
                        "som_marks" to emptyList<Map<String, Any>>(),
                        "jpeg_bytes" to null
                    )
                )
                return@execute
            }
            lastScreenshotAtMs = System.currentTimeMillis()
            takeScreenshot(Display.DEFAULT_DISPLAY, screenshotExecutor, object : TakeScreenshotCallback {
                override fun onSuccess(screenshot: ScreenshotResult) {
                    try {
                        val hardwareBuffer = screenshot.hardwareBuffer
                        val colorSpace = screenshot.colorSpace
                        val bitmap = Bitmap.wrapHardwareBuffer(hardwareBuffer, colorSpace)
                            ?.copy(Bitmap.Config.ARGB_8888, true)
                        hardwareBuffer.close()

                        if (bitmap == null) {
                            callback(
                                mapOf(
                                    "status" to "error",
                                    "redacted" to false,
                                    "som_marks" to somMarks,
                                    "jpeg_bytes" to null
                                )
                            )
                            return
                        }

                        // Synchronous Pre-Encode Zero-Leak Pixel Redaction
                        if (isCurrentPackageProtected()) {
                            bitmap.eraseColor(Color.BLACK)
                            val redactedStream = ByteArrayOutputStream()
                            bitmap.compress(Bitmap.CompressFormat.JPEG, 70, redactedStream)
                            bitmap.recycle()
                            callback(
                                mapOf(
                                    "status" to "protected",
                                    "redacted" to true,
                                    "active_package" to activePackageName,
                                    "som_marks" to emptyList<Map<String, Any>>(),
                                    "jpeg_bytes" to redactedStream.toByteArray()
                                )
                            )
                            return
                        }

                        renderSomOverlaysOnBitmap(bitmap, somMarks)
                        val out = ByteArrayOutputStream()
                        bitmap.compress(Bitmap.CompressFormat.JPEG, 82, out)
                        val bytes = out.toByteArray()
                        bitmap.recycle()

                        callback(
                            mapOf(
                                "status" to "done",
                                "redacted" to false,
                                "active_package" to activePackageName,
                                "ui_tree_hash" to uiHash,
                                "som_marks" to somMarks,
                                "jpeg_bytes" to bytes
                            )
                        )
                    } catch (e: Exception) {
                        callback(
                            mapOf(
                                "status" to "error",
                                "error" to (e.message ?: "SoM capture failed"),
                                "som_marks" to somMarks,
                                "jpeg_bytes" to null
                            )
                        )
                    }
                }

                override fun onFailure(errorCode: Int) {
                    callback(
                        mapOf(
                            "status" to "screenshot_error",
                            "error_code" to errorCode,
                            "ui_tree_hash" to uiHash,
                            "som_marks" to somMarks,
                            "jpeg_bytes" to null
                        )
                    )
                }
            })
        }
    }

    private fun collectInteractiveSomCandidates(
        annotateAllInteractive: Boolean
    ): List<Map<String, Any>> {
        if (isCurrentPackageProtected()) return emptyList()

        val roots = mutableListOf<AccessibilityNodeInfo>()
        try {
            val interactiveWindows = windows
            if (interactiveWindows != null && interactiveWindows.isNotEmpty()) {
                for (win in interactiveWindows) {
                    val r = win.root
                    if (r != null) roots.add(r)
                }
            }
        } catch (_: Exception) {}
        if (roots.isEmpty()) {
            rootInActiveWindow?.let { roots.add(it) }
        }

        val marks = mutableListOf<Map<String, Any>>()
        val seenBounds = HashSet<String>()
        var nextMarkId = 1

        fun visit(node: AccessibilityNodeInfo?) {
            if (node == null || nextMarkId > 60) return
            if (node.isPassword) return

            val bounds = Rect()
            node.getBoundsInScreen(bounds)
            val validSize = bounds.width() >= 16 && bounds.height() >= 16 &&
                bounds.right > 0 && bounds.bottom > 0

            val interactive = node.isClickable || node.isEditable || node.isCheckable
            val text = node.text?.toString()?.trim() ?: ""
            val desc = node.contentDescription?.toString()?.trim() ?: ""
            val unlabeled = text.isEmpty() && desc.isEmpty()

            if (validSize && interactive && (annotateAllInteractive || unlabeled)) {
                val key = "${bounds.left},${bounds.top},${bounds.right},${bounds.bottom}"
                if (seenBounds.add(key)) {
                    val entry = mutableMapOf<String, Any>(
                        "mark_id" to nextMarkId,
                        "x" to bounds.centerX(),
                        "y" to bounds.centerY(),
                        "unlabeled" to unlabeled,
                        "className" to (node.className?.toString() ?: ""),
                        "bounds" to mapOf(
                            "left" to bounds.left,
                            "top" to bounds.top,
                            "right" to bounds.right,
                            "bottom" to bounds.bottom
                        )
                    )
                    if (text.isNotEmpty()) entry["text"] = text
                    if (desc.isNotEmpty()) entry["contentDescription"] = desc
                    node.viewIdResourceName?.let { entry["id"] = it }
                    marks.add(entry)
                    nextMarkId++
                }
            }

            for (i in 0 until node.childCount) {
                visit(node.getChild(i))
            }
        }

        for (r in roots) {
            visit(r)
        }
        return marks
    }

    private fun renderSomOverlaysOnBitmap(
        bitmap: Bitmap,
        somMarks: List<Map<String, Any>>
    ) {
        if (somMarks.isEmpty()) return
        val canvas = Canvas(bitmap)
        val boxPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 3f
            color = Color.rgb(255, 64, 129)
        }
        val pillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = Color.argb(230, 220, 20, 90)
        }
        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 26f
            isFakeBoldText = true
        }

        for (mark in somMarks) {
            val markId = mark["mark_id"] as? Int ?: continue
            @Suppress("UNCHECKED_CAST")
            val b = mark["bounds"] as? Map<String, Int> ?: continue
            val left = (b["left"] ?: 0).toFloat()
            val top = (b["top"] ?: 0).toFloat()
            val right = (b["right"] ?: 0).toFloat()
            val bottom = (b["bottom"] ?: 0).toFloat()

            canvas.drawRect(left, top, right, bottom, boxPaint)
            val label = "#$markId"
            val textW = textPaint.measureText(label)
            val pillLeft = left.coerceAtLeast(2f)
            val pillTop = (top - 32f).coerceAtLeast(2f)
            val pillRect = RectF(pillLeft, pillTop, pillLeft + textW + 16f, pillTop + 30f)
            canvas.drawRoundRect(pillRect, 6f, 6f, pillPaint)
            canvas.drawText(label, pillLeft + 8f, pillTop + 23f, textPaint)
        }
    }

    /**
     * Injects text into an editable input field (or currently focused field)
     */
    fun inputText(text: String, viewId: String? = null): Boolean {
        if (isCurrentPackageProtected()) {
            return false
        }
        val root = rootInActiveWindow ?: return false

        val targetNode: AccessibilityNodeInfo? = if (!viewId.isNullOrBlank()) {
            val nodes = root.findAccessibilityNodeInfosByViewId(viewId)
            nodes.firstOrNull { it.isEditable } ?: nodes.firstOrNull()
        } else {
            root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        }

        if (targetNode != null) {
            val arguments = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
            }
            return targetNode.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, arguments)
        }
        return false
    }

    /**
     * Performs a scroll forward (down) or backward (up) on the scrollable container
     */
    fun scroll(forward: Boolean = true): Boolean {
        if (isCurrentPackageProtected()) {
            return false
        }
        val root = rootInActiveWindow ?: return false
        val action = if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD

        fun findAndScroll(node: AccessibilityNodeInfo?): Boolean {
            if (node == null) return false
            if (node.isScrollable && node.performAction(action)) {
                return true
            }
            for (i in 0 until node.childCount) {
                if (findAndScroll(node.getChild(i))) return true
            }
            return false
        }

        return findAndScroll(root)
    }

    /**
     * Clicks an accessibility node using ACTION_CLICK with parent traversal,
     * falling back to physical coordinate injection if needed.
     */
    fun clickNodeOrTap(node: AccessibilityNodeInfo?): Boolean {
        if (node == null || isCurrentPackageProtected()) return false

        // 1. Direct ACTION_CLICK
        if (node.isClickable && node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
            return true
        }

        // 2. Traversal to clickable parent
        var parent = node.parent
        while (parent != null) {
            if (parent.isClickable && parent.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                return true
            }
            parent = parent.parent
        }

        // 3. Fallback: Physical coordinate tap at bounding box center
        val bounds = Rect()
        node.getBoundsInScreen(bounds)
        if (bounds.width() > 0 && bounds.height() > 0) {
            return injectTap(bounds.centerX().toFloat(), bounds.centerY().toFloat())
        }
        return false
    }

    /**
     * Finds and clicks the prominent Call / Dial button in dialer apps.
     */
    fun clickCallButton(): Boolean {
        if (isCurrentPackageProtected()) return false
        val root = rootInActiveWindow ?: return false

        fun searchCallNode(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            if (node == null) return null
            val desc = node.contentDescription?.toString()?.lowercase() ?: ""
            val text = node.text?.toString()?.lowercase() ?: ""
            val id = node.viewIdResourceName?.lowercase() ?: ""

            val matchesCall = desc.contains("call") || desc.contains("dial") || desc.contains("voice call") ||
                    text == "call" || text == "dial" ||
                    id.contains("dialpad_floating_action_button") || id.contains("call_button") ||
                    id.contains("floating_action_button") || id.contains("dial_button")

            if (matchesCall && (node.isClickable || node.isCheckable || node.className?.contains("Button") == true || node.className?.contains("ImageView") == true)) {
                return node
            }

            for (i in 0 until node.childCount) {
                val found = searchCallNode(node.getChild(i))
                if (found != null) return found
            }
            return null
        }

        val callNode = searchCallNode(root)
        if (callNode != null) {
            return clickNodeOrTap(callNode)
        }
        return false
    }

    /**
     * Finds and selects the requested SIM card if a dual-SIM chooser dialog is active.
     */
    fun chooseSimCard(simSlot: Int = 1, simName: String? = null): Boolean {
        if (isCurrentPackageProtected()) return false
        val root = rootInActiveWindow ?: return false

        val targetNameLower = simName?.lowercase()?.trim()
        val slotString = simSlot.toString()

        fun searchSimNode(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            if (node == null) return null
            val desc = node.contentDescription?.toString()?.lowercase() ?: ""
            val text = node.text?.toString()?.lowercase() ?: ""
            val id = node.viewIdResourceName?.lowercase() ?: ""

            val matchesSim = when {
                !targetNameLower.isNullOrEmpty() && (text.contains(targetNameLower) || desc.contains(targetNameLower)) -> true
                text.contains("sim $slotString") || desc.contains("sim $slotString") -> true
                text.contains("sim$slotString") || desc.contains("sim$slotString") -> true
                text.contains("slot $slotString") || desc.contains("slot $slotString") -> true
                text.contains("phone $slotString") || desc.contains("phone $slotString") -> true
                id.contains("sim_$slotString") || id.contains("sim$slotString") -> true
                (text == slotString || desc == slotString) && (node.isClickable || node.parent?.isClickable == true) -> true
                else -> false
            }

            if (matchesSim) {
                return node
            }

            for (i in 0 until node.childCount) {
                val found = searchSimNode(node.getChild(i))
                if (found != null) return found
            }
            return null
        }

        val simNode = searchSimNode(root)
        if (simNode != null) {
            return clickNodeOrTap(simNode)
        }
        return false
    }

    /**
     * Finds and clicks a contact list item matching the search query.
     */
    fun findAndClickContact(query: String): Boolean {
        if (isCurrentPackageProtected()) return false
        val root = rootInActiveWindow ?: return false
        val qLower = query.lowercase().trim()

        fun searchContactNode(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            if (node == null) return null
            val text = node.text?.toString()?.lowercase() ?: ""
            val desc = node.contentDescription?.toString()?.lowercase() ?: ""

            if ((text.contains(qLower) || desc.contains(qLower)) && !text.contains("search") && !desc.contains("search")) {
                return node
            }

            for (i in 0 until node.childCount) {
                val found = searchContactNode(node.getChild(i))
                if (found != null) return found
            }
            return null
        }

        val contactNode = searchContactNode(root)
        if (contactNode != null) {
            return clickNodeOrTap(contactNode)
        }
        return false
    }
}
