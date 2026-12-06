package com.veldrine.zen_ai

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import kotlin.math.roundToInt

/**
 * Floating onscreen assistant button rendered as a system overlay window
 * (TYPE_APPLICATION_OVERLAY), modeled on the Android-Copilot overlay.
 *
 * - Draggable within screen bounds; position persists for the service lifetime.
 * - Single tap toggles voice listening via [AssistantForegroundService.toggleListening].
 */
class FloatingButtonOverlay(
    private val context: Context,
    private val service: AssistantForegroundService,
) {
    private val windowManager =
        context.getSystemService(Context.WINDOW_SERVICE) as WindowManager

    private var rootView: FrameLayout? = null
    private var params: WindowManager.LayoutParams? = null
    private var isAttached = false

    fun isShowing(): Boolean = isAttached

    fun canDraw(): Boolean = Settings.canDrawOverlays(context)

    fun show() {
        if (isAttached || !canDraw()) return

        val density = context.resources.displayMetrics.density
        val sizePx = (56 * density).roundToInt()
        val marginPx = (16 * density).roundToInt()

        val circle = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(Color.parseColor("#0D9488"))
            setStroke((2 * density).roundToInt(), Color.parseColor("#5EEAD4"))
        }

        val icon = ImageView(context).apply {
            setImageResource(android.R.drawable.ic_btn_speak_now)
            setColorFilter(Color.WHITE)
            scaleType = ImageView.ScaleType.CENTER_INSIDE
            val pad = (14 * density).roundToInt()
            setPadding(pad, pad, pad, pad)
        }

        val view = FrameLayout(context).apply {
            background = circle
            addView(icon, FrameLayout.LayoutParams(sizePx, sizePx))
            elevation = 8 * density
        }

        val lp = WindowManager.LayoutParams(
            sizePx,
            sizePx,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_SECURE,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.BOTTOM or Gravity.END
            x = marginPx
            y = (180 * density).roundToInt()
        }

        attachDrag(view, lp)

        try {
            windowManager.addView(view, lp)
            rootView = view
            params = lp
            isAttached = true
        } catch (_: Exception) {
            rootView = null
            params = null
        }
    }

    fun hide() {
        val view = rootView ?: return
        try {
            windowManager.removeView(view)
        } catch (_: Exception) {}
        rootView = null
        params = null
        isAttached = false
    }

    // ------------------------------------------------------------------
    // Drag & tap handling
    // ------------------------------------------------------------------

    private var downRawX = 0f
    private var downRawY = 0f
    private var downParamX = 0
    private var downParamY = 0
    private var downAt = 0L
    private var moved = false

    private fun attachDrag(view: View, lp: WindowManager.LayoutParams) {
        view.setOnTouchListener { _, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    downRawX = event.rawX
                    downRawY = event.rawY
                    downParamX = lp.x
                    downParamY = lp.y
                    downAt = System.currentTimeMillis()
                    moved = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - downRawX
                    val dy = event.rawY - downRawY
                    if (!moved && (kotlin.math.abs(dx) > 12 || kotlin.math.abs(dy) > 12)) {
                        moved = true
                    }
                    if (!moved) return@setOnTouchListener true
                    val metrics = context.resources.displayMetrics
                    val maxX = (metrics.widthPixels - view.width).coerceAtLeast(0)
                    val maxY = (metrics.heightPixels - view.height).coerceAtLeast(0)
                    lp.x = (downParamX - dx).roundToInt().coerceIn(0, maxX)
                    lp.y = (downParamY - dy).roundToInt().coerceIn(0, maxY)
                    try {
                        windowManager.updateViewLayout(view, lp)
                    } catch (_: Exception) {}
                    true
                }
                MotionEvent.ACTION_UP -> {
                    val wasTap = !moved &&
                        System.currentTimeMillis() - downAt < 400
                    if (wasTap) {
                        service.toggleListening()
                    }
                    true
                }
                else -> false
            }
        }
    }
}
