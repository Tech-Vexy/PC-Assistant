import 'dart:io';
import 'package:flutter/services.dart';
import '../generated/device_operations_api.g.dart';

/// Android device operations service for hardware controls, system metrics,
/// media playback, and device administration.
/// Powered by type-safe Pigeon contracts ([DeviceOperationsHostApi]) with
/// seamless backward compatibility for legacy `Map<String, dynamic>` tool consumers.
class DeviceOperationsPigeonService {
  static DeviceOperationsPigeonService? _instance;
  static const MethodChannel _channel =
      MethodChannel('com.veldrine.zen_ai/bridge');

  final DeviceOperationsHostApi _hostApi;
  final bool _isAndroid;

  DeviceOperationsPigeonService._({
    DeviceOperationsHostApi? hostApi,
    bool? isAndroid,
  })  : _hostApi = hostApi ?? DeviceOperationsHostApi(),
        _isAndroid = isAndroid ?? Platform.isAndroid;

  static DeviceOperationsPigeonService get instance {
    _instance ??= DeviceOperationsPigeonService._();
    return _instance!;
  }

  /// Factory constructor for testing and mock injection.
  factory DeviceOperationsPigeonService.custom({
    DeviceOperationsHostApi? hostApi,
    bool? isAndroid,
  }) {
    return DeviceOperationsPigeonService._(
      hostApi: hostApi,
      isAndroid: isAndroid,
    );
  }

  // --- BATTERY ---

  /// Queries battery status using strongly-typed Pigeon host API.
  Future<BatteryStatusDto> getBatteryStatusTyped() async {
    if (!_isAndroid) {
      return BatteryStatusDto(
        status: 'error',
        percentage: -1,
        isCharging: false,
        powerState: 'unknown',
        platform: 'android',
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.getBatteryStatus();
    } catch (e) {
      try {
        final res = await _channel
            .invokeMethod<Map<dynamic, dynamic>>('getBatteryStatus');
        if (res != null) {
          return BatteryStatusDto(
            status: res['status'] as String? ?? 'error',
            percentage: (res['percentage'] as num?)?.toInt() ?? -1,
            isCharging: res['isCharging'] as bool? ?? false,
            powerState: res['powerState'] as String? ?? 'unknown',
            powerSource: res['powerSource'] as String?,
            temperatureC: (res['temperatureC'] as num?)?.toDouble(),
            powerSaverEnabled: res['powerSaverEnabled'] as bool?,
            platform: 'android',
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return BatteryStatusDto(
        status: 'error',
        percentage: -1,
        isCharging: false,
        powerState: 'unknown',
        platform: 'android',
        error: e.toString(),
      );
    }
  }

  /// Queries battery status (backward compatible Map format).
  Future<Map<String, dynamic>> getBatteryStatus() async {
    final dto = await getBatteryStatusTyped();
    return {
      'status': dto.status,
      'percentage': dto.percentage,
      'isCharging': dto.isCharging,
      'powerState': dto.powerState,
      if (dto.powerSource != null) 'powerSource': dto.powerSource,
      if (dto.temperatureC != null) 'temperatureC': dto.temperatureC,
      if (dto.powerSaverEnabled != null)
        'powerSaverEnabled': dto.powerSaverEnabled,
      'platform': dto.platform,
      if (dto.error != null) 'error': dto.error,
    };
  }

  // --- STORAGE ---

  /// Queries storage info using strongly-typed Pigeon host API.
  Future<StorageMetricsDto> getStorageInfoTyped() async {
    if (!_isAndroid) {
      return StorageMetricsDto(
        status: 'error',
        storageTotalGb: 0.0,
        storageAvailableGb: 0.0,
        storageUsedPercent: 0.0,
        platform: 'android',
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.getStorageInfo();
    } catch (e) {
      try {
        final res = await _channel
            .invokeMethod<Map<dynamic, dynamic>>('getStorageInfo');
        if (res != null) {
          return StorageMetricsDto(
            status: res['status'] as String? ?? 'error',
            storageTotalGb: (res['storageTotalGb'] as num?)?.toDouble() ?? 0.0,
            storageAvailableGb:
                (res['storageAvailableGb'] as num?)?.toDouble() ?? 0.0,
            storageUsedPercent:
                (res['storageUsedPercent'] as num?)?.toDouble() ?? 0.0,
            ramTotalMb: (res['ramTotalMb'] as num?)?.toInt(),
            ramAvailableMb: (res['ramAvailableMb'] as num?)?.toInt(),
            lowMemory: res['lowMemory'] as bool?,
            platform: 'android',
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return StorageMetricsDto(
        status: 'error',
        storageTotalGb: 0.0,
        storageAvailableGb: 0.0,
        storageUsedPercent: 0.0,
        platform: 'android',
        error: e.toString(),
      );
    }
  }

  /// Queries storage info (backward compatible Map format).
  Future<Map<String, dynamic>> getStorageInfo() async {
    final dto = await getStorageInfoTyped();
    return {
      'status': dto.status,
      'storageTotalGb': dto.storageTotalGb,
      'storageAvailableGb': dto.storageAvailableGb,
      'storageUsedPercent': dto.storageUsedPercent,
      if (dto.ramTotalMb != null) 'ramTotalMb': dto.ramTotalMb,
      if (dto.ramAvailableMb != null) 'ramAvailableMb': dto.ramAvailableMb,
      if (dto.lowMemory != null) 'lowMemory': dto.lowMemory,
      'platform': dto.platform,
      if (dto.error != null) 'error': dto.error,
    };
  }

  // --- VOLUME ---

  /// Queries volume using strongly-typed Pigeon host API.
  Future<VolumeStatusDto> getVolumeTyped({String stream = 'media'}) async {
    if (!_isAndroid) {
      return VolumeStatusDto(
        status: 'error',
        stream: stream,
        levelPercent: 0,
        isMuted: false,
        platform: 'android',
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.getVolume(stream);
    } catch (e) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'getVolume',
          {'stream': stream},
        );
        if (res != null) {
          return VolumeStatusDto(
            status: res['status'] as String? ?? 'error',
            stream: res['stream'] as String? ?? stream,
            levelPercent: (res['levelPercent'] as num?)?.toInt() ?? 0,
            isMuted: res['isMuted'] as bool? ?? false,
            rawVolume: (res['rawVolume'] as num?)?.toInt(),
            maxVolume: (res['maxVolume'] as num?)?.toInt(),
            ringerMode: res['ringerMode'] as String?,
            platform: 'android',
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return VolumeStatusDto(
        status: 'error',
        stream: stream,
        levelPercent: 0,
        isMuted: false,
        platform: 'android',
        error: e.toString(),
      );
    }
  }

  /// Queries volume (backward compatible Map format).
  Future<Map<String, dynamic>> getVolume({String stream = 'media'}) async {
    final dto = await getVolumeTyped(stream: stream);
    return {
      'status': dto.status,
      'stream': dto.stream,
      'levelPercent': dto.levelPercent,
      'isMuted': dto.isMuted,
      if (dto.rawVolume != null) 'rawVolume': dto.rawVolume,
      if (dto.maxVolume != null) 'maxVolume': dto.maxVolume,
      if (dto.ringerMode != null) 'ringerMode': dto.ringerMode,
      'platform': dto.platform,
      if (dto.error != null) 'error': dto.error,
    };
  }

  /// Sets volume using strongly-typed Pigeon host API.
  Future<VolumeStatusDto> setVolumeTyped({
    String stream = 'media',
    int? level,
    String? action,
  }) async {
    if (!_isAndroid) {
      return VolumeStatusDto(
        status: 'error',
        stream: stream,
        levelPercent: 0,
        isMuted: false,
        platform: 'android',
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.setVolume(stream, level, action);
    } catch (e) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'setVolume',
          {
            'stream': stream,
            if (level != null) 'level': level,
            if (action != null) 'action': action,
          },
        );
        if (res != null) {
          return VolumeStatusDto(
            status: res['status'] as String? ?? 'error',
            stream: res['stream'] as String? ?? stream,
            levelPercent: (res['levelPercent'] as num?)?.toInt() ?? 0,
            isMuted: res['isMuted'] as bool? ?? false,
            rawVolume: (res['rawVolume'] as num?)?.toInt(),
            maxVolume: (res['maxVolume'] as num?)?.toInt(),
            ringerMode: res['ringerMode'] as String?,
            previousLevelPercent:
                (res['previousLevelPercent'] as num?)?.toInt(),
            action: res['action'] as String?,
            platform: 'android',
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return VolumeStatusDto(
        status: 'error',
        stream: stream,
        levelPercent: 0,
        isMuted: false,
        platform: 'android',
        error: e.toString(),
      );
    }
  }

  /// Sets volume (backward compatible Map format).
  Future<Map<String, dynamic>> setVolume({
    String stream = 'media',
    int? level,
    String? action,
  }) async {
    final dto =
        await setVolumeTyped(stream: stream, level: level, action: action);
    return {
      'status': dto.status,
      'stream': dto.stream,
      'levelPercent': dto.levelPercent,
      'isMuted': dto.isMuted,
      if (dto.rawVolume != null) 'rawVolume': dto.rawVolume,
      if (dto.maxVolume != null) 'maxVolume': dto.maxVolume,
      if (dto.ringerMode != null) 'ringerMode': dto.ringerMode,
      if (dto.previousLevelPercent != null)
        'previousLevelPercent': dto.previousLevelPercent,
      if (dto.action != null) 'action': dto.action,
      'platform': dto.platform,
      if (dto.error != null) 'error': dto.error,
    };
  }

  // --- RINGER MODE ---

  /// Sets ringer mode using strongly-typed Pigeon host API.
  Future<VolumeStatusDto> setRingerModeTyped(String mode) async {
    if (!_isAndroid) {
      return VolumeStatusDto(
        status: 'error',
        stream: 'ring',
        levelPercent: 0,
        isMuted: false,
        platform: 'android',
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.setRingerMode(mode);
    } catch (e) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'setRingerMode',
          {'mode': mode},
        );
        if (res != null) {
          return VolumeStatusDto(
            status: res['status'] as String? ?? 'error',
            stream: res['stream'] as String? ?? 'ring',
            levelPercent: (res['levelPercent'] as num?)?.toInt() ?? 0,
            isMuted: res['isMuted'] as bool? ?? false,
            ringerMode: res['ringerMode'] as String?,
            platform: 'android',
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return VolumeStatusDto(
        status: 'error',
        stream: 'ring',
        levelPercent: 0,
        isMuted: false,
        platform: 'android',
        error: e.toString(),
      );
    }
  }

  /// Sets ringer mode (backward compatible Map format).
  Future<Map<String, dynamic>> setRingerMode(String mode) async {
    final dto = await setRingerModeTyped(mode);
    return {
      'status': dto.status,
      'stream': dto.stream,
      'levelPercent': dto.levelPercent,
      'isMuted': dto.isMuted,
      if (dto.ringerMode != null) 'ringerMode': dto.ringerMode,
      'platform': dto.platform,
      if (dto.error != null) 'error': dto.error,
    };
  }

  // --- MEDIA CONTROL ---

  /// Controls media playback using strongly-typed Pigeon host API.
  Future<MediaControlResultDto> controlMediaTyped(String command) async {
    if (!_isAndroid) {
      return MediaControlResultDto(
        status: 'error',
        command: command,
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.controlMedia(command);
    } catch (e) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'controlMedia',
          {'command': command},
        );
        if (res != null) {
          return MediaControlResultDto(
            status: res['status'] as String? ?? 'error',
            command: res['command'] as String? ?? command,
            engine: res['engine'] as String?,
            error: res['error'] as String?,
            title: res['title'] as String?,
            artist: res['artist'] as String?,
            isPlaying: res['isPlaying'] as bool?,
          );
        }
      } catch (_) {}
      return MediaControlResultDto(
        status: 'error',
        command: command,
        error: e.toString(),
      );
    }
  }

  /// Controls media playback (backward compatible Map format).
  Future<Map<String, dynamic>> controlMedia(String command) async {
    final dto = await controlMediaTyped(command);
    return {
      'status': dto.status,
      'command': dto.command,
      if (dto.engine != null) 'engine': dto.engine,
      if (dto.error != null) 'error': dto.error,
      if (dto.title != null) 'title': dto.title,
      if (dto.artist != null) 'artist': dto.artist,
      if (dto.isPlaying != null) 'isPlaying': dto.isPlaying,
    };
  }

  // --- BRIGHTNESS ---

  /// Sets brightness using strongly-typed Pigeon host API.
  Future<BrightnessResultDto> setBrightnessTyped({
    int? level,
    bool? auto,
  }) async {
    if (!_isAndroid) {
      return BrightnessResultDto(
        status: 'error',
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.setBrightness(level, auto);
    } catch (e) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'setBrightness',
          {
            if (level != null) 'level': level,
            if (auto != null) 'auto': auto,
          },
        );
        if (res != null) {
          return BrightnessResultDto(
            status: res['status'] as String? ?? 'error',
            levelPercent: (res['levelPercent'] as num?)?.toInt(),
            auto: res['auto'] as bool?,
            engine: res['engine'] as String?,
            message: res['message'] as String?,
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return BrightnessResultDto(
        status: 'error',
        error: e.toString(),
      );
    }
  }

  /// Sets brightness (backward compatible Map format).
  Future<Map<String, dynamic>> setBrightness({int? level, bool? auto}) async {
    final dto = await setBrightnessTyped(level: level, auto: auto);
    return {
      'status': dto.status,
      if (dto.levelPercent != null) 'levelPercent': dto.levelPercent,
      if (dto.auto != null) 'auto': dto.auto,
      if (dto.engine != null) 'engine': dto.engine,
      if (dto.message != null) 'message': dto.message,
      if (dto.error != null) 'error': dto.error,
    };
  }

  // --- FLASHLIGHT ---

  /// Toggles flashlight using strongly-typed Pigeon host API.
  Future<FlashlightResultDto> toggleFlashlightTyped({
    required bool enabled,
  }) async {
    if (!_isAndroid) {
      return FlashlightResultDto(
        status: 'error',
        flashlightEnabled: false,
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.toggleFlashlight(enabled);
    } catch (e) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'toggleFlashlight',
          {'enabled': enabled},
        );
        if (res != null) {
          return FlashlightResultDto(
            status: res['status'] as String? ?? 'error',
            flashlightEnabled: res['flashlightEnabled'] as bool? ?? false,
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return FlashlightResultDto(
        status: 'error',
        flashlightEnabled: false,
        error: e.toString(),
      );
    }
  }

  /// Toggles flashlight (backward compatible Map format).
  Future<Map<String, dynamic>> toggleFlashlight({
    required bool enabled,
  }) async {
    final dto = await toggleFlashlightTyped(enabled: enabled);
    return {
      'status': dto.status,
      'flashlightEnabled': dto.flashlightEnabled,
      if (dto.error != null) 'error': dto.error,
    };
  }

  // --- DEVICE LOCK ---

  /// Checks device lock status using strongly-typed Pigeon host API.
  Future<bool> isDeviceLockedTyped() async {
    if (!_isAndroid) return false;
    try {
      return await _hostApi.isDeviceLocked();
    } catch (_) {
      try {
        final locked = await _channel.invokeMethod<bool>('isDeviceLocked');
        return locked ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Checks device lock status (backward compatible bool return).
  Future<bool> isDeviceLocked() async {
    return isDeviceLockedTyped();
  }

  // --- DEVICE ADMIN ---

  /// Queries device admin status using strongly-typed Pigeon host API.
  Future<DeviceAdminStatusDto> getDeviceAdminStatusTyped() async {
    if (!_isAndroid) {
      return DeviceAdminStatusDto(
        status: 'error',
        platform: 'android',
        isDeviceAdminActive: false,
        isDeviceLocked: false,
        isDeviceSecure: false,
        storageEncrypted: false,
        lockscreenToolPolicy: 'safe_hands_free_only',
        securityWarnings: const [],
        error: 'Not supported on this platform',
      );
    }
    try {
      return await _hostApi.getDeviceAdminStatus();
    } catch (e) {
      try {
        final res = await _channel
            .invokeMethod<Map<dynamic, dynamic>>('getDeviceAdminStatus');
        if (res != null) {
          return DeviceAdminStatusDto(
            status: res['status'] as String? ?? 'error',
            platform: 'android',
            isDeviceAdminActive: res['isDeviceAdminActive'] as bool? ?? false,
            isDeviceLocked: res['isDeviceLocked'] as bool? ?? false,
            isDeviceSecure: res['isDeviceSecure'] as bool? ?? false,
            storageEncrypted: res['storageEncrypted'] as bool? ?? false,
            encryptionLabel: res['encryptionLabel'] as String?,
            assistantUnlockEnabled: res['assistantUnlockEnabled'] as bool?,
            lockscreenToolPolicy: res['lockscreenToolPolicy'] as String? ??
                'safe_hands_free_only',
            securityWarnings:
                (res['securityWarnings'] as List<dynamic>?)?.cast<String?>() ??
                    const [],
            error: res['error'] as String?,
          );
        }
      } catch (_) {}
      return DeviceAdminStatusDto(
        status: 'error',
        platform: 'android',
        isDeviceAdminActive: false,
        isDeviceLocked: false,
        isDeviceSecure: false,
        storageEncrypted: false,
        lockscreenToolPolicy: 'safe_hands_free_only',
        securityWarnings: const [],
        error: e.toString(),
      );
    }
  }

  /// Queries device admin status (backward compatible Map format).
  Future<Map<String, dynamic>> getDeviceAdminStatus() async {
    final dto = await getDeviceAdminStatusTyped();
    return {
      'status': dto.status,
      'platform': dto.platform,
      'isDeviceAdminActive': dto.isDeviceAdminActive,
      'isDeviceLocked': dto.isDeviceLocked,
      'isDeviceSecure': dto.isDeviceSecure,
      'storageEncrypted': dto.storageEncrypted,
      if (dto.encryptionLabel != null) 'encryptionLabel': dto.encryptionLabel,
      if (dto.assistantUnlockEnabled != null)
        'assistantUnlockEnabled': dto.assistantUnlockEnabled,
      'lockscreenToolPolicy': dto.lockscreenToolPolicy,
      'securityWarnings': dto.securityWarnings,
      if (dto.error != null) 'error': dto.error,
    };
  }

  /// Requests device admin elevation using strongly-typed Pigeon host API.
  Future<bool> requestDeviceAdminTyped() async {
    if (!_isAndroid) return false;
    try {
      return await _hostApi.requestDeviceAdmin();
    } catch (_) {
      try {
        await _channel.invokeMethod('requestDeviceAdmin');
        return true;
      } catch (_) {
        return false;
      }
    }
  }

  /// Requests device admin elevation (backward compatible void return).
  Future<void> requestDeviceAdmin() async {
    await requestDeviceAdminTyped();
  }

  // --- LAUNCH APP ---

  /// Launches an app using strongly-typed Pigeon host API.
  Future<bool> launchAppTyped(String packageName) async {
    if (!_isAndroid) return false;
    try {
      return await _hostApi.launchApp(packageName);
    } catch (_) {
      try {
        final success = await _channel.invokeMethod<bool>(
          'launchApp',
          {'packageName': packageName},
        );
        return success ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Launches an app (backward compatible bool return).
  Future<bool> launchApp(String packageName) async {
    return launchAppTyped(packageName);
  }

  // --- SYSTEM SETTINGS ---

  /// Opens system settings using strongly-typed Pigeon host API.
  Future<bool> openSystemSettingsTyped({String? panel}) async {
    if (!_isAndroid) return false;
    try {
      return await _hostApi.openSystemSettings(panel);
    } catch (_) {
      try {
        final success = await _channel.invokeMethod<bool>(
          'openSystemSettings',
          {if (panel != null) 'panel': panel},
        );
        return success ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Opens system settings (backward compatible bool return).
  Future<bool> openSystemSettings({String? panel}) async {
    return openSystemSettingsTyped(panel: panel);
  }
}
