package com.veldrine.zen_ai.controllers

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.Intent
import android.graphics.Path
import android.provider.Settings
import com.veldrine.zen_ai.AccessibilityHostApi
import com.veldrine.zen_ai.AssistantAccessibilityService
import com.veldrine.zen_ai.SomCaptureResultDto
import com.veldrine.zen_ai.SwipeRequest
import com.veldrine.zen_ai.SystemInterruptStateDto
import com.veldrine.zen_ai.TapRequest
import com.veldrine.zen_ai.UiSettledResultDto

/**
 * Controller handling native Android Accessibility, UI automation, gestures,
 * Set-of-Mark visual grounding, and UI stability synchronization via Pigeon.
 */
class AccessibilityBridgeController(private val context: Context) : AccessibilityHostApi {

    override fun isAccessibilityEnabled(): Boolean {
        val enabledServices = Settings.Secure.getString(
            context.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ) ?: ""
        val expected = "${context.packageName}/${AssistantAccessibilityService::class.java.canonicalName}"
        return enabledServices.contains(expected) || AssistantAccessibilityService.instance != null
    }

    override fun openAccessibilitySettings(): Boolean {
        return try {
            val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun clickByText(text: String, viewId: String?): Boolean {
        return AssistantAccessibilityService.instance?.clickByText(text, viewId) ?: false
    }

    override fun updateProtectedPackages(packages: List<String>) {
        AssistantAccessibilityService.setCustomProtectedPackagesStatic(packages)
        AssistantAccessibilityService.instance?.updateCustomProtectedPackages(packages)
    }

    override fun injectTap(request: TapRequest, callback: (Result<Boolean>) -> Unit) {
        val service = AssistantAccessibilityService.instance
        if (service == null) {
            callback(Result.success(false))
            return
        }

        val dispatched = service.injectTap(request.x.toFloat(), request.y.toFloat()) { ok ->
            callback(Result.success(ok))
        }
        if (!dispatched) {
            callback(Result.success(false))
        }
    }

    override fun injectSwipe(request: SwipeRequest, callback: (Result<Boolean>) -> Unit) {
        val service = AssistantAccessibilityService.instance
        if (service == null) {
            callback(Result.success(false))
            return
        }

        val path = Path().apply {
            moveTo(request.startX.toFloat(), request.startY.toFloat())
            lineTo(request.endX.toFloat(), request.endY.toFloat())
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, request.durationMs)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()

        val dispatched = service.dispatchGesture(
            gesture,
            object : AccessibilityService.GestureResultCallback() {
                override fun onCompleted(gestureDescription: GestureDescription?) {
                    callback(Result.success(true))
                }

                override fun onCancelled(gestureDescription: GestureDescription?) {
                    callback(Result.success(false))
                }
            },
            null
        )

        if (!dispatched) {
            callback(Result.success(false))
        }
    }

    override fun performNavigation(action: Long): Boolean {
        return AssistantAccessibilityService.instance?.performNavigation(action.toInt()) ?: false
    }

    override fun getActivePackageName(): String? {
        return AssistantAccessibilityService.instance?.activePackageName
    }

    override fun takeScreenCapture(callback: (Result<ByteArray?>) -> Unit) {
        val service = AssistantAccessibilityService.instance
        if (service == null) {
            callback(Result.success(null))
            return
        }
        service.takeScreenCapture { bytes ->
            callback(Result.success(bytes))
        }
    }

    @Suppress("UNCHECKED_CAST")
    override fun captureScreenWithSom(
        annotateAllInteractive: Boolean,
        callback: (Result<SomCaptureResultDto>) -> Unit
    ) {
        val service = AssistantAccessibilityService.instance
        if (service == null) {
            callback(
                Result.success(
                    SomCaptureResultDto(
                        status = "accessibility_unavailable",
                        redacted = false,
                        screenshotJpeg = null,
                        somMarks = emptyList()
                    )
                )
            )
            return
        }

        service.captureScreenWithSom(annotateAllInteractive) { payload ->
            val status = payload["status"] as? String ?: "error"
            val redacted = payload["redacted"] as? Boolean ?: false
            val jpegBytes = payload["jpeg_bytes"] as? ByteArray
            val marks = (payload["som_marks"] as? List<Map<String?, Any?>?>) ?: emptyList()
            val error = payload["error"] as? String

            callback(
                Result.success(
                    SomCaptureResultDto(
                        status = status,
                        redacted = redacted,
                        screenshotJpeg = jpegBytes,
                        somMarks = marks,
                        error = error
                    )
                )
            )
        }
    }

    override fun waitForUiSettled(
        quietWindowMs: Long,
        maxWaitMs: Long,
        callback: (Result<UiSettledResultDto>) -> Unit
    ) {
        val service = AssistantAccessibilityService.instance
        if (service == null) {
            callback(
                Result.success(
                    UiSettledResultDto(
                        settled = true,
                        waitedMs = 0L,
                        uiTreeHash = "unavailable"
                    )
                )
            )
            return
        }

        service.waitForUiSettled(quietWindowMs, maxWaitMs) { payload ->
            val settled = payload["settled"] as? Boolean ?: true
            val waited = (payload["waited_ms"] as? Number)?.toLong() ?: 0L
            val treeHash = payload["ui_tree_hash"] as? String

            callback(
                Result.success(
                    UiSettledResultDto(
                        settled = settled,
                        waitedMs = waited,
                        uiTreeHash = treeHash
                    )
                )
            )
        }
    }

    override fun getSystemInterruptState(): SystemInterruptStateDto {
        val state = AssistantAccessibilityService.instance?.getSystemInterruptState()
        return if (state != null) {
            SystemInterruptStateDto(
                interrupted = state["interrupted"] as? Boolean ?: false,
                interruptType = state["interrupt_type"] as? String ?: "none",
                callState = state["call_state"] as? String ?: "idle",
                isPermissionDialog = state["is_permission_dialog"] as? Boolean ?: false,
                isLowBatteryDialog = state["is_low_battery_dialog"] as? Boolean ?: false
            )
        } else {
            SystemInterruptStateDto(
                interrupted = false,
                interruptType = "none",
                callState = "idle",
                isPermissionDialog = false,
                isLowBatteryDialog = false
            )
        }
    }

    override fun resolvePermissionModal(allow: Boolean): Boolean {
        return AssistantAccessibilityService.instance?.resolveRuntimePermissionModal(allow) ?: false
    }

    override fun inputText(text: String, viewId: String?): Boolean {
        return AssistantAccessibilityService.instance?.inputText(text, viewId) ?: false
    }

    override fun scroll(forward: Boolean): Boolean {
        return AssistantAccessibilityService.instance?.scroll(forward) ?: false
    }
}
