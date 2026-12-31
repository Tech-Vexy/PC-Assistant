import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/platform/generated/device_operations_api.g.dart',
    kotlinOut: 'android/app/src/main/kotlin/com/veldrine/zen_ai/DeviceOperationsApi.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.veldrine.zen_ai'),
  ),
)
class BatteryStatusDto {
  String status;
  int percentage;
  bool isCharging;
  String powerState;
  String? powerSource;
  double? temperatureC;
  bool? powerSaverEnabled;
  String platform;
  String? error;

  BatteryStatusDto({
    required this.status,
    required this.percentage,
    required this.isCharging,
    required this.powerState,
    this.powerSource,
    this.temperatureC,
    this.powerSaverEnabled,
    required this.platform,
    this.error,
  });
}

class StorageMetricsDto {
  String status;
  double storageTotalGb;
  double storageAvailableGb;
  double storageUsedPercent;
  int? ramTotalMb;
  int? ramAvailableMb;
  bool? lowMemory;
  String platform;
  String? error;

  StorageMetricsDto({
    required this.status,
    required this.storageTotalGb,
    required this.storageAvailableGb,
    required this.storageUsedPercent,
    this.ramTotalMb,
    this.ramAvailableMb,
    this.lowMemory,
    required this.platform,
    this.error,
  });
}

class VolumeStatusDto {
  String status;
  String stream;
  int levelPercent;
  bool isMuted;
  int? rawVolume;
  int? maxVolume;
  String? ringerMode;
  int? previousLevelPercent;
  String? action;
  String platform;
  String? error;

  VolumeStatusDto({
    required this.status,
    required this.stream,
    required this.levelPercent,
    required this.isMuted,
    this.rawVolume,
    this.maxVolume,
    this.ringerMode,
    this.previousLevelPercent,
    this.action,
    required this.platform,
    this.error,
  });
}

class DeviceAdminStatusDto {
  String status;
  String platform;
  bool isDeviceAdminActive;
  bool isDeviceLocked;
  bool isDeviceSecure;
  bool storageEncrypted;
  String? encryptionLabel;
  bool? assistantUnlockEnabled;
  String lockscreenToolPolicy;
  List<String?> securityWarnings;
  String? error;

  DeviceAdminStatusDto({
    required this.status,
    required this.platform,
    required this.isDeviceAdminActive,
    required this.isDeviceLocked,
    required this.isDeviceSecure,
    required this.storageEncrypted,
    this.encryptionLabel,
    this.assistantUnlockEnabled,
    required this.lockscreenToolPolicy,
    required this.securityWarnings,
    this.error,
  });
}

class MediaControlResultDto {
  String status;
  String command;
  String? engine;
  String? error;
  String? title;
  String? artist;
  bool? isPlaying;

  MediaControlResultDto({
    required this.status,
    required this.command,
    this.engine,
    this.error,
    this.title,
    this.artist,
    this.isPlaying,
  });
}

class BrightnessResultDto {
  String status;
  int? levelPercent;
  bool? auto;
  String? engine;
  String? message;
  String? error;

  BrightnessResultDto({
    required this.status,
    this.levelPercent,
    this.auto,
    this.engine,
    this.message,
    this.error,
  });
}

class FlashlightResultDto {
  String status;
  bool flashlightEnabled;
  String? error;

  FlashlightResultDto({
    required this.status,
    required this.flashlightEnabled,
    this.error,
  });
}

@HostApi()
abstract class DeviceOperationsHostApi {
  BatteryStatusDto getBatteryStatus();

  StorageMetricsDto getStorageInfo();

  VolumeStatusDto getVolume(String stream);

  VolumeStatusDto setVolume(String stream, int? level, String? action);

  VolumeStatusDto setRingerMode(String mode);

  MediaControlResultDto controlMedia(String command);

  BrightnessResultDto setBrightness(int? level, bool? auto);

  FlashlightResultDto toggleFlashlight(bool enabled);

  bool isDeviceLocked();

  DeviceAdminStatusDto getDeviceAdminStatus();

  bool requestDeviceAdmin();

  bool launchApp(String target);

  bool openSystemSettings(String? panel);
}
