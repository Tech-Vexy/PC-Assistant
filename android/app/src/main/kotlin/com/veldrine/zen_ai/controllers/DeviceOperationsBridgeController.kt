package com.veldrine.zen_ai.controllers

import android.app.ActivityManager
import android.app.KeyguardManager
import android.app.NotificationManager
import android.app.admin.DevicePolicyManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.PowerManager
import android.os.StatFs
import android.os.SystemClock
import android.provider.Settings
import android.view.KeyEvent
import com.veldrine.zen_ai.AssistantDeviceAdminReceiver
import com.veldrine.zen_ai.BatteryStatusDto
import com.veldrine.zen_ai.BrightnessResultDto
import com.veldrine.zen_ai.DeviceAdminStatusDto
import com.veldrine.zen_ai.DeviceOperationsHostApi
import com.veldrine.zen_ai.FlashlightResultDto
import com.veldrine.zen_ai.MediaControlResultDto
import com.veldrine.zen_ai.StorageMetricsDto
import com.veldrine.zen_ai.VolumeStatusDto

/**
 * Controller handling native Android device operations, hardware controls,
 * system metrics, media playback, and device administration via Pigeon.
 */
class DeviceOperationsBridgeController(private val context: Context) : DeviceOperationsHostApi {

    private fun resolveAudioStreamType(stream: String): Int {
        return when (stream.lowercase()) {
            "ring", "ringer" -> AudioManager.STREAM_RING
            "alarm" -> AudioManager.STREAM_ALARM
            "notification", "notifications" -> AudioManager.STREAM_NOTIFICATION
            "call", "voice", "voice_call" -> AudioManager.STREAM_VOICE_CALL
            else -> AudioManager.STREAM_MUSIC
        }
    }

    override fun getBatteryStatus(): BatteryStatusDto {
        return try {
            val intentFilter = IntentFilter(Intent.ACTION_BATTERY_CHANGED)
            val batteryStatus = context.registerReceiver(null, intentFilter)
            val level = batteryStatus?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
            val scale = batteryStatus?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
            val pct = if (level >= 0 && scale > 0) ((level * 100L) / scale) else -1L
            val statusInt = batteryStatus?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
            val isCharging = statusInt == BatteryManager.BATTERY_STATUS_CHARGING ||
                statusInt == BatteryManager.BATTERY_STATUS_FULL
            val plugged = batteryStatus?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
            val powerSource = when (plugged) {
                BatteryManager.BATTERY_PLUGGED_AC -> "ac"
                BatteryManager.BATTERY_PLUGGED_USB -> "usb"
                BatteryManager.BATTERY_PLUGGED_WIRELESS -> "wireless"
                else -> "battery"
            }
            val tempTenths = batteryStatus?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0) ?: 0
            val powerManager = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            BatteryStatusDto(
                status = "done",
                percentage = pct,
                isCharging = isCharging,
                powerState = if (isCharging) "charging" else "discharging",
                powerSource = powerSource,
                temperatureC = tempTenths / 10.0,
                powerSaverEnabled = powerManager.isPowerSaveMode,
                platform = "android"
            )
        } catch (e: Exception) {
            BatteryStatusDto(
                status = "error",
                percentage = -1L,
                isCharging = false,
                powerState = "unknown",
                platform = "android",
                error = e.message ?: "Failed to query battery"
            )
        }
    }

    override fun getStorageInfo(): StorageMetricsDto {
        return try {
            val stat = StatFs(Environment.getDataDirectory().path)
            val totalBytes = stat.blockSizeLong * stat.blockCountLong
            val availableBytes = stat.blockSizeLong * stat.availableBlocksLong
            val usedBytes = totalBytes - availableBytes
            val usedPct = if (totalBytes > 0) ((usedBytes * 100.0) / totalBytes) else 0.0

            val activityManager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            val memInfo = ActivityManager.MemoryInfo()
            activityManager.getMemoryInfo(memInfo)

            StorageMetricsDto(
                status = "done",
                storageTotalGb = Math.round((totalBytes / 1073741824.0) * 100.0) / 100.0,
                storageAvailableGb = Math.round((availableBytes / 1073741824.0) * 100.0) / 100.0,
                storageUsedPercent = Math.round(usedPct * 10.0) / 10.0,
                ramTotalMb = memInfo.totalMem / 1048576L,
                ramAvailableMb = memInfo.availMem / 1048576L,
                lowMemory = memInfo.lowMemory,
                platform = "android"
            )
        } catch (e: Exception) {
            StorageMetricsDto(
                status = "error",
                storageTotalGb = 0.0,
                storageAvailableGb = 0.0,
                storageUsedPercent = 0.0,
                platform = "android",
                error = e.message ?: "Failed to read storage info"
            )
        }
    }

    override fun getVolume(stream: String): VolumeStatusDto {
        return try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val streamType = resolveAudioStreamType(stream)
            val current = audio.getStreamVolume(streamType)
            val max = audio.getStreamMaxVolume(streamType).coerceAtLeast(1)
            val pct = ((current * 100L) / max)
            val isMuted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                audio.isStreamMute(streamType)
            } else {
                current == 0
            }
            val ringerMode = when (audio.ringerMode) {
                AudioManager.RINGER_MODE_SILENT -> "silent"
                AudioManager.RINGER_MODE_VIBRATE -> "vibrate"
                else -> "normal"
            }
            VolumeStatusDto(
                status = "done",
                stream = stream,
                levelPercent = pct,
                isMuted = isMuted,
                rawVolume = current.toLong(),
                maxVolume = max.toLong(),
                ringerMode = ringerMode,
                platform = "android"
            )
        } catch (e: Exception) {
            VolumeStatusDto(
                status = "error",
                stream = stream,
                levelPercent = 0L,
                isMuted = false,
                platform = "android",
                error = e.message ?: "Failed to query volume"
            )
        }
    }

    override fun setVolume(stream: String, level: Long?, action: String?): VolumeStatusDto {
        return try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val streamType = resolveAudioStreamType(stream)
            val max = audio.getStreamMaxVolume(streamType).coerceAtLeast(1)
            val previousRaw = audio.getStreamVolume(streamType)
            val previousPct = ((previousRaw * 100L) / max)

            when (action?.lowercase()) {
                "up", "raise", "increase" ->
                    audio.adjustStreamVolume(streamType, AudioManager.ADJUST_RAISE, 0)
                "down", "lower", "decrease" ->
                    audio.adjustStreamVolume(streamType, AudioManager.ADJUST_LOWER, 0)
                "mute" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    audio.adjustStreamVolume(streamType, AudioManager.ADJUST_MUTE, 0)
                } else {
                    audio.setStreamVolume(streamType, 0, 0)
                }
                "unmute" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    audio.adjustStreamVolume(streamType, AudioManager.ADJUST_UNMUTE, 0)
                }
                else -> if (level != null) {
                    val clamped = level.coerceIn(0L, 100L)
                    val targetRaw = Math.round((clamped / 100.0) * max).toInt()
                    audio.setStreamVolume(streamType, targetRaw, 0)
                }
            }

            val updatedRaw = audio.getStreamVolume(streamType)
            val updatedPct = ((updatedRaw * 100L) / max)
            val isMuted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                audio.isStreamMute(streamType)
            } else {
                updatedRaw == 0
            }

            VolumeStatusDto(
                status = "done",
                stream = stream,
                levelPercent = updatedPct,
                isMuted = isMuted,
                previousLevelPercent = previousPct,
                action = action,
                platform = "android"
            )
        } catch (e: Exception) {
            VolumeStatusDto(
                status = "error",
                stream = stream,
                levelPercent = 0L,
                isMuted = false,
                platform = "android",
                error = e.message ?: "Failed to adjust volume"
            )
        }
    }

    override fun setRingerMode(mode: String): VolumeStatusDto {
        return try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val normalized = mode.lowercase()
            if ((normalized == "silent" || normalized == "dnd") &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
                !notifManager.isNotificationPolicyAccessGranted
            ) {
                val intent = Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                }
                context.startActivity(intent)
                return VolumeStatusDto(
                    status = "permission_required",
                    stream = "ring",
                    levelPercent = 0L,
                    isMuted = true,
                    ringerMode = normalized,
                    platform = "android",
                    error = "Do Not Disturb policy access required; opened system settings."
                )
            }
            audio.ringerMode = when (normalized) {
                "silent", "dnd" -> AudioManager.RINGER_MODE_SILENT
                "vibrate" -> AudioManager.RINGER_MODE_VIBRATE
                else -> AudioManager.RINGER_MODE_NORMAL
            }
            VolumeStatusDto(
                status = "done",
                stream = "ring",
                levelPercent = 50L,
                isMuted = normalized == "silent",
                ringerMode = normalized,
                platform = "android"
            )
        } catch (e: Exception) {
            VolumeStatusDto(
                status = "error",
                stream = "ring",
                levelPercent = 0L,
                isMuted = false,
                platform = "android",
                error = e.message ?: "Failed to set ringer mode"
            )
        }
    }

    /**
     * Returns the active media session controller bound through our
     * NotificationListenerService (Android-Copilot MediaTools pattern).
     * Returns null when notification access is not granted or no media is playing.
     */
    private fun activeMediaController(): MediaController? {
        return try {
            val sessionManager =
                context.getSystemService(Context.MEDIA_SESSION_SERVICE) as? MediaSessionManager
                    ?: return null
            val listenerComponent = ComponentName(
                context,
                com.veldrine.zen_ai.AssistantNotificationListenerService::class.java
            )
            sessionManager.getActiveSessions(listenerComponent).firstOrNull()
        } catch (_: Exception) {
            null
        }
    }

    private fun nowPlayingInfo(controller: MediaController): Triple<String?, String?, Boolean?> {
        val meta = controller.metadata
        val title = meta?.getString(MediaMetadata.METADATA_KEY_TITLE)
        val artist = meta?.getString(MediaMetadata.METADATA_KEY_ARTIST)
        val isPlaying = controller.playbackState?.state == PlaybackState.STATE_PLAYING
        return Triple(title, artist, isPlaying)
    }

    override fun controlMedia(command: String): MediaControlResultDto {
        val normalized = command.lowercase().trim()
        val isInfoCommand = normalized == "info" || normalized == "status" ||
            normalized == "now_playing" || normalized == "whats_playing"

        // Tier-1: MediaSession transport via Notification Listener access.
        val controller = activeMediaController()
        if (isInfoCommand) {
            if (controller == null) {
                return MediaControlResultDto(
                    status = "error",
                    command = command,
                    engine = "media_session",
                    error = "No active media session — start playback or grant Notification access."
                )
            }
            val (title, artist, isPlaying) = nowPlayingInfo(controller)
            return MediaControlResultDto(
                status = "done",
                command = command,
                engine = "media_session",
                title = title,
                artist = artist,
                isPlaying = isPlaying
            )
        }

        if (controller != null) {
            try {
                val transport = controller.transportControls
                when (normalized) {
                    "play", "resume" -> transport.play()
                    "pause" -> transport.pause()
                    "next", "skip" -> transport.skipToNext()
                    "previous", "prev" -> transport.skipToPrevious()
                    "stop" -> transport.stop()
                    "playpause", "toggle" -> {
                        val state = controller.playbackState?.state
                        if (state == PlaybackState.STATE_PLAYING) transport.pause()
                        else transport.play()
                    }
                    else -> throw IllegalArgumentException("Unhandled media command")
                }
                val (title, artist, isPlaying) = nowPlayingInfo(controller)
                return MediaControlResultDto(
                    status = "done",
                    command = command,
                    engine = "media_session",
                    title = title,
                    artist = artist,
                    isPlaying = isPlaying
                )
            } catch (_: Exception) {
                // Fall back to AudioManager key events below.
            }
        }

        // Tier-2 fallback: legacy AudioManager media key dispatch.
        return try {
            val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val keyCode = when (normalized) {
                "play" -> KeyEvent.KEYCODE_MEDIA_PLAY
                "pause" -> KeyEvent.KEYCODE_MEDIA_PAUSE
                "next", "skip" -> KeyEvent.KEYCODE_MEDIA_NEXT
                "previous", "prev" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS
                "stop" -> KeyEvent.KEYCODE_MEDIA_STOP
                "playpause", "toggle" -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
                else -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
            }
            val now = SystemClock.uptimeMillis()
            audio.dispatchMediaKeyEvent(KeyEvent(now, now, KeyEvent.ACTION_DOWN, keyCode, 0))
            audio.dispatchMediaKeyEvent(KeyEvent(now, now, KeyEvent.ACTION_UP, keyCode, 0))
            MediaControlResultDto(status = "done", command = command, engine = "audio_manager")
        } catch (e: Exception) {
            MediaControlResultDto(status = "error", command = command, error = e.message ?: "Failed to control media")
        }
    }

    override fun setBrightness(level: Long?, auto: Boolean?): BrightnessResultDto {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !Settings.System.canWrite(context)) {
                val intent = Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS).apply {
                    data = Uri.parse("package:${context.packageName}")
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                }
                context.startActivity(intent)
                return BrightnessResultDto(
                    status = "permission_required",
                    message = "Modify System Settings permission required; opened permission screen."
                )
            }
            if (auto != null) {
                Settings.System.putInt(
                    context.contentResolver,
                    Settings.System.SCREEN_BRIGHTNESS_MODE,
                    if (auto) Settings.System.SCREEN_BRIGHTNESS_MODE_AUTOMATIC
                    else Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL
                )
            }
            if (level != null) {
                val clamped = level.coerceIn(0L, 100L)
                val raw = Math.round((clamped / 100.0) * 255.0).toInt().coerceIn(1, 255)
                Settings.System.putInt(
                    context.contentResolver,
                    Settings.System.SCREEN_BRIGHTNESS_MODE,
                    Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL
                )
                Settings.System.putInt(context.contentResolver, Settings.System.SCREEN_BRIGHTNESS, raw)
            }
            BrightnessResultDto(status = "done", levelPercent = level, auto = auto, engine = "settings_system")
        } catch (e: Exception) {
            BrightnessResultDto(status = "error", error = e.message ?: "Failed to update brightness")
        }
    }

    override fun toggleFlashlight(enabled: Boolean): FlashlightResultDto {
        return try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                return FlashlightResultDto(status = "error", flashlightEnabled = false, error = "Flashlight requires Android 6.0+")
            }
            val cameraManager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val cameraId = cameraManager.cameraIdList.firstOrNull { id ->
                val chars = cameraManager.getCameraCharacteristics(id)
                chars.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true
            } ?: return FlashlightResultDto(status = "error", flashlightEnabled = false, error = "No camera flash hardware found")
            cameraManager.setTorchMode(cameraId, enabled)
            FlashlightResultDto(status = "done", flashlightEnabled = enabled)
        } catch (e: Exception) {
            FlashlightResultDto(status = "error", flashlightEnabled = false, error = e.message ?: "Failed to toggle flashlight")
        }
    }

    override fun isDeviceLocked(): Boolean {
        val km = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        return km != null && (km.isKeyguardLocked || km.isDeviceLocked)
    }

    override fun getDeviceAdminStatus(): DeviceAdminStatusDto {
        return try {
            val dpm = context.getSystemService(Context.DEVICE_POLICY_SERVICE) as DevicePolicyManager
            val km = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            val adminComponent = AssistantDeviceAdminReceiver.getComponentName(context)

            val isAdmin = dpm.isAdminActive(adminComponent)
            val isKeyguardLocked = km.isKeyguardLocked
            val isDeviceLocked = km.isDeviceLocked || isKeyguardLocked
            val isDeviceSecure = km.isDeviceSecure

            val encCode = dpm.storageEncryptionStatus
            val isEncrypted = encCode == DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE ||
                encCode == DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE_PER_USER ||
                encCode == DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE_DEFAULT_KEY

            val warnings = mutableListOf<String?>()
            if (!isDeviceSecure) {
                warnings.add("OS screen lock is not configured.")
            }
            if (!isAdmin) {
                warnings.add("Zen Device Administrator elevation is not active.")
            }

            DeviceAdminStatusDto(
                status = "done",
                platform = "android",
                isDeviceAdminActive = isAdmin,
                isDeviceLocked = isDeviceLocked,
                isDeviceSecure = isDeviceSecure,
                storageEncrypted = isEncrypted,
                encryptionLabel = if (isEncrypted) "active" else "inactive",
                assistantUnlockEnabled = true,
                lockscreenToolPolicy = "safe_hands_free_only",
                securityWarnings = warnings
            )
        } catch (e: Exception) {
            DeviceAdminStatusDto(
                status = "error",
                platform = "android",
                isDeviceAdminActive = false,
                isDeviceLocked = false,
                isDeviceSecure = false,
                storageEncrypted = false,
                lockscreenToolPolicy = "safe_hands_free_only",
                securityWarnings = emptyList(),
                error = e.message ?: "Failed to query device admin status"
            )
        }
    }

    override fun requestDeviceAdmin(): Boolean {
        return try {
            val adminComponent = AssistantDeviceAdminReceiver.getComponentName(context)
            val intent = Intent(DevicePolicyManager.ACTION_ADD_DEVICE_ADMIN).apply {
                putExtra(DevicePolicyManager.EXTRA_DEVICE_ADMIN, adminComponent)
                putExtra(
                    DevicePolicyManager.EXTRA_ADD_EXPLANATION,
                    "Zen uses least-privilege Device Admin to lock the screen on command and protect device security."
                )
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun launchApp(target: String): Boolean {
        if (target.isBlank()) return false
        val pm = context.packageManager
        val launchIntent = pm.getLaunchIntentForPackage(target)
        if (launchIntent != null) {
            launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(launchIntent)
            return true
        }
        return false
    }

    override fun openSystemSettings(panel: String?): Boolean {
        return try {
            val action = when (panel?.lowercase()?.trim()) {
                "wifi", "network" -> Settings.ACTION_WIFI_SETTINGS
                "bluetooth" -> Settings.ACTION_BLUETOOTH_SETTINGS
                "sound", "volume" -> Settings.ACTION_SOUND_SETTINGS
                "display", "brightness" -> Settings.ACTION_DISPLAY_SETTINGS
                "battery", "power" -> Settings.ACTION_BATTERY_SAVER_SETTINGS
                "storage" -> Settings.ACTION_INTERNAL_STORAGE_SETTINGS
                "apps" -> Settings.ACTION_APPLICATION_SETTINGS
                "accessibility" -> Settings.ACTION_ACCESSIBILITY_SETTINGS
                else -> Settings.ACTION_SETTINGS
            }
            val intent = Intent(action).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            try {
                val intent = Intent(Settings.ACTION_SETTINGS).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK
                }
                context.startActivity(intent)
                true
            } catch (_: Exception) {
                false
            }
        }
    }
}
