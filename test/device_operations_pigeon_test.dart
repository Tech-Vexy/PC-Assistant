// ignore_for_file: non_constant_identifier_names
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/platform/generated/device_operations_api.g.dart';
import 'package:device_assistant/platform/android/android_bridge.dart';

// ---------------------------------------------------------------------------
// Mock implementation of DeviceOperationsHostApi for testing.
// ---------------------------------------------------------------------------
class _MockDeviceOpsApi implements DeviceOperationsHostApi {
  @override
  String get pigeonVar_messageChannelSuffix => '';

  @override
  BinaryMessenger? get pigeonVar_binaryMessenger => null;

  // Configurable return values
  BatteryStatusDto batteryResult = BatteryStatusDto(
    status: 'done',
    percentage: 72,
    isCharging: true,
    powerState: 'charging',
    powerSource: 'usb',
    temperatureC: 28.5,
    powerSaverEnabled: false,
    platform: 'android',
  );

  StorageMetricsDto storageResult = StorageMetricsDto(
    status: 'done',
    storageTotalGb: 128.0,
    storageAvailableGb: 54.3,
    storageUsedPercent: 57.6,
    ramTotalMb: 6000,
    ramAvailableMb: 2048,
    lowMemory: false,
    platform: 'android',
  );

  VolumeStatusDto volumeResult = VolumeStatusDto(
    status: 'done',
    stream: 'media',
    levelPercent: 60,
    isMuted: false,
    rawVolume: 9,
    maxVolume: 15,
    ringerMode: 'normal',
    platform: 'android',
  );

  VolumeStatusDto setVolumeResult = VolumeStatusDto(
    status: 'done',
    stream: 'media',
    levelPercent: 80,
    isMuted: false,
    previousLevelPercent: 60,
    platform: 'android',
  );

  VolumeStatusDto ringerResult = VolumeStatusDto(
    status: 'done',
    stream: 'ring',
    levelPercent: 50,
    isMuted: false,
    ringerMode: 'vibrate',
    platform: 'android',
  );

  MediaControlResultDto mediaResult = MediaControlResultDto(
    status: 'done',
    command: 'play_pause',
    engine: 'audio_manager',
  );

  BrightnessResultDto brightnessResult = BrightnessResultDto(
    status: 'done',
    levelPercent: 75,
    auto: false,
    engine: 'settings_system',
  );

  FlashlightResultDto flashlightResult = FlashlightResultDto(
    status: 'done',
    flashlightEnabled: true,
  );

  bool deviceLockedResult = false;

  DeviceAdminStatusDto deviceAdminResult = DeviceAdminStatusDto(
    status: 'done',
    platform: 'android',
    isDeviceAdminActive: true,
    isDeviceLocked: false,
    isDeviceSecure: true,
    storageEncrypted: true,
    encryptionLabel: 'active',
    assistantUnlockEnabled: true,
    lockscreenToolPolicy: 'safe_hands_free_only',
    securityWarnings: [],
  );

  bool requestDeviceAdminResult = true;
  bool launchAppResult = true;
  bool openSystemSettingsResult = true;

  @override
  Future<BatteryStatusDto> getBatteryStatus() async => batteryResult;

  @override
  Future<StorageMetricsDto> getStorageInfo() async => storageResult;

  @override
  Future<VolumeStatusDto> getVolume(String stream) async => volumeResult;

  @override
  Future<VolumeStatusDto> setVolume(
          String stream, int? level, String? action) async =>
      setVolumeResult;

  @override
  Future<VolumeStatusDto> setRingerMode(String mode) async => ringerResult;

  @override
  Future<MediaControlResultDto> controlMedia(String command) async =>
      mediaResult;

  @override
  Future<BrightnessResultDto> setBrightness(int? level, bool? auto) async =>
      brightnessResult;

  @override
  Future<FlashlightResultDto> toggleFlashlight(bool enabled) async =>
      flashlightResult;

  @override
  Future<bool> isDeviceLocked() async => deviceLockedResult;

  @override
  Future<DeviceAdminStatusDto> getDeviceAdminStatus() async =>
      deviceAdminResult;

  @override
  Future<bool> requestDeviceAdmin() async => requestDeviceAdminResult;

  @override
  Future<bool> launchApp(String target) async => launchAppResult;

  @override
  Future<bool> openSystemSettings(String? panel) async =>
      openSystemSettingsResult;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DeviceOperationsHostApi via AndroidBridge mock injection', () {
    late _MockDeviceOpsApi mockApi;
    late AndroidBridge bridge;

    setUp(() {
      mockApi = _MockDeviceOpsApi();
      bridge = AndroidBridge(
        isAndroid: true,
        deviceOpsApi: mockApi,
      );
    });

    // -----------------------------------------------------------------------
    // getBatteryStatus
    // -----------------------------------------------------------------------
    test('getBatteryStatus returns expected map fields', () async {
      final result = await bridge.getBatteryStatus();
      expect(result['status'], equals('done'));
      expect(result['percentage'], equals(72));
      expect(result['isCharging'], isTrue);
      expect(result['powerSource'], equals('usb'));
      expect(result['temperatureC'], closeTo(28.5, 0.01));
      expect(result['powerSaverEnabled'], isFalse);
      expect(result['platform'], equals('android'));
    });

    // -----------------------------------------------------------------------
    // getStorageInfo
    // -----------------------------------------------------------------------
    test('getStorageInfo returns expected map fields', () async {
      final result = await bridge.getStorageInfo();
      expect(result['status'], equals('done'));
      expect(result['storageTotalGb'], closeTo(128.0, 0.01));
      expect(result['storageAvailableGb'], closeTo(54.3, 0.01));
      expect(result['storageUsedPercent'], closeTo(57.6, 0.01));
      expect(result['ramTotalMb'], equals(6000));
      expect(result['ramAvailableMb'], equals(2048));
      expect(result['lowMemory'], isFalse);
      expect(result['platform'], equals('android'));
    });

    // -----------------------------------------------------------------------
    // getVolume
    // -----------------------------------------------------------------------
    test('getVolume returns expected volume fields', () async {
      final result = await bridge.getVolume(stream: 'media');
      expect(result['status'], equals('done'));
      expect(result['stream'], equals('media'));
      expect(result['levelPercent'], equals(60));
      expect(result['isMuted'], isFalse);
      expect(result['rawVolume'], equals(9));
      expect(result['maxVolume'], equals(15));
      expect(result['ringerMode'], equals('normal'));
    });

    // -----------------------------------------------------------------------
    // setVolume
    // -----------------------------------------------------------------------
    test('setVolume returns updated volume status', () async {
      final result = await bridge.setVolume(stream: 'media', level: 80);
      expect(result['status'], equals('done'));
      expect(result['levelPercent'], equals(80));
      expect(result['previousLevelPercent'], equals(60));
    });

    // -----------------------------------------------------------------------
    // setRingerMode
    // -----------------------------------------------------------------------
    test('setRingerMode returns ringer status', () async {
      final result = await bridge.setRingerMode('vibrate');
      expect(result['status'], equals('done'));
      expect(result['ringerMode'], equals('vibrate'));
      expect(result['stream'], equals('ring'));
    });

    // -----------------------------------------------------------------------
    // controlMedia
    // -----------------------------------------------------------------------
    test('controlMedia dispatches play_pause', () async {
      final result = await bridge.controlMedia('play_pause');
      expect(result['status'], equals('done'));
      expect(result['command'], equals('play_pause'));
      expect(result['engine'], equals('audio_manager'));
    });

    // -----------------------------------------------------------------------
    // setBrightness
    // -----------------------------------------------------------------------
    test('setBrightness returns brightness result', () async {
      final result = await bridge.setBrightness(level: 75);
      expect(result['status'], equals('done'));
      expect(result['levelPercent'], equals(75));
      expect(result['auto'], isFalse);
      expect(result['engine'], equals('settings_system'));
    });

    // -----------------------------------------------------------------------
    // toggleFlashlight
    // -----------------------------------------------------------------------
    test('toggleFlashlight on returns done', () async {
      final result = await bridge.toggleFlashlight(enabled: true);
      expect(result['status'], equals('done'));
      expect(result['flashlightEnabled'], isTrue);
    });

    // -----------------------------------------------------------------------
    // isDeviceLocked
    // -----------------------------------------------------------------------
    test('isDeviceLocked returns false when unlocked', () async {
      mockApi.deviceLockedResult = false;
      expect(await bridge.isDeviceLocked(), isFalse);
    });

    test('isDeviceLocked returns true when locked', () async {
      mockApi.deviceLockedResult = true;
      expect(await bridge.isDeviceLocked(), isTrue);
    });

    // -----------------------------------------------------------------------
    // getDeviceAdminStatus
    // -----------------------------------------------------------------------
    test('getDeviceAdminStatus returns full security posture', () async {
      final result = await bridge.getDeviceAdminStatus();
      expect(result['status'], equals('done'));
      expect(result['isDeviceAdminActive'], isTrue);
      expect(result['isDeviceSecure'], isTrue);
      expect(result['storageEncrypted'], isTrue);
      expect(result['encryptionLabel'], equals('active'));
      expect(result['lockscreenToolPolicy'], equals('safe_hands_free_only'));
      expect(result['securityWarnings'], isEmpty);
    });
  });

  // =========================================================================
  // DTO encode / decode round-trip tests (no bridge needed)
  // =========================================================================
  group('DeviceOps DTO encode/decode round-trips', () {
    test('BatteryStatusDto round-trip', () {
      final dto = BatteryStatusDto(
        status: 'done',
        percentage: 55,
        isCharging: false,
        powerState: 'discharging',
        powerSource: 'battery',
        temperatureC: 32.1,
        powerSaverEnabled: true,
        platform: 'android',
      );
      final decoded = BatteryStatusDto.decode(dto.encode());
      expect(decoded.status, equals('done'));
      expect(decoded.percentage, equals(55));
      expect(decoded.isCharging, isFalse);
      expect(decoded.powerSource, equals('battery'));
      expect(decoded.temperatureC, closeTo(32.1, 0.01));
      expect(decoded.powerSaverEnabled, isTrue);
    });

    test('StorageMetricsDto round-trip', () {
      final dto = StorageMetricsDto(
        status: 'done',
        storageTotalGb: 256.0,
        storageAvailableGb: 100.0,
        storageUsedPercent: 60.9,
        ramTotalMb: 8192,
        ramAvailableMb: 3000,
        lowMemory: false,
        platform: 'android',
      );
      final decoded = StorageMetricsDto.decode(dto.encode());
      expect(decoded.storageTotalGb, closeTo(256.0, 0.01));
      expect(decoded.ramTotalMb, equals(8192));
      expect(decoded.lowMemory, isFalse);
    });

    test('VolumeStatusDto round-trip', () {
      final dto = VolumeStatusDto(
        status: 'done',
        stream: 'ring',
        levelPercent: 40,
        isMuted: false,
        rawVolume: 6,
        maxVolume: 15,
        ringerMode: 'vibrate',
        previousLevelPercent: 60,
        action: 'down',
        platform: 'android',
      );
      final decoded = VolumeStatusDto.decode(dto.encode());
      expect(decoded.stream, equals('ring'));
      expect(decoded.levelPercent, equals(40));
      expect(decoded.ringerMode, equals('vibrate'));
      expect(decoded.previousLevelPercent, equals(60));
      expect(decoded.action, equals('down'));
    });

    test('DeviceAdminStatusDto round-trip', () {
      final dto = DeviceAdminStatusDto(
        status: 'done',
        platform: 'android',
        isDeviceAdminActive: true,
        isDeviceLocked: false,
        isDeviceSecure: true,
        storageEncrypted: true,
        encryptionLabel: 'active',
        assistantUnlockEnabled: true,
        lockscreenToolPolicy: 'safe_hands_free_only',
        securityWarnings: ['Zen Device Administrator elevation is not active.'],
      );
      final decoded = DeviceAdminStatusDto.decode(dto.encode());
      expect(decoded.isDeviceAdminActive, isTrue);
      expect(decoded.storageEncrypted, isTrue);
      expect(decoded.encryptionLabel, equals('active'));
      expect(decoded.securityWarnings.length, equals(1));
      expect(decoded.securityWarnings[0],
          equals('Zen Device Administrator elevation is not active.'));
    });

    test('MediaControlResultDto round-trip', () {
      final dto = MediaControlResultDto(
        status: 'done',
        command: 'next',
        engine: 'audio_manager',
      );
      final decoded = MediaControlResultDto.decode(dto.encode());
      expect(decoded.command, equals('next'));
      expect(decoded.engine, equals('audio_manager'));
      expect(decoded.error, isNull);
    });

    test('BrightnessResultDto round-trip', () {
      final dto = BrightnessResultDto(
        status: 'done',
        levelPercent: 50,
        auto: false,
        engine: 'settings_system',
      );
      final decoded = BrightnessResultDto.decode(dto.encode());
      expect(decoded.levelPercent, equals(50));
      expect(decoded.auto, isFalse);
      expect(decoded.engine, equals('settings_system'));
    });

    test('FlashlightResultDto round-trip', () {
      final dto = FlashlightResultDto(
        status: 'done',
        flashlightEnabled: false,
      );
      final decoded = FlashlightResultDto.decode(dto.encode());
      expect(decoded.status, equals('done'));
      expect(decoded.flashlightEnabled, isFalse);
      expect(decoded.error, isNull);
    });

    test('FlashlightResultDto error round-trip', () {
      final dto = FlashlightResultDto(
        status: 'error',
        flashlightEnabled: false,
        error: 'No camera flash hardware found',
      );
      final decoded = FlashlightResultDto.decode(dto.encode());
      expect(decoded.status, equals('error'));
      expect(decoded.error, equals('No camera flash hardware found'));
    });
  });
}
