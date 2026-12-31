import 'dart:io';

import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_definition.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';
import 'package:device_assistant/platform/common/device_operations_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ToolDefinitions Device Operations Declarations', () {
    test(
      'exposes cross-platform and Android-specific device ops on Android',
      () {
        final names = ToolDefinitions.getAllDeclarations(isAndroid: true)
            .map((d) => d['name'] as String)
            .toSet();

        const expectedAndroidTools = <String>{
          'get_clipboard',
          'set_clipboard',
          'get_battery_status',
          'get_storage_info',
          'get_volume',
          'set_volume',
          'set_ringer_mode',
          'control_media',
          'set_brightness',
          'open_url',
          'open_system_settings',
          'get_network_info',
          'lock_device',
          'toggle_flashlight',
          'set_alarm',
          'set_timer',
          'create_calendar_event',
          'share_content',
          'get_sms_messages',
        };

        for (final tool in expectedAndroidTools) {
          expect(names, contains(tool), reason: 'Missing Android tool: $tool');
        }
      },
    );

    test(
      'exposes cross-platform and Desktop-specific device ops on Desktop',
      () {
        final names = ToolDefinitions.getAllDeclarations(isAndroid: false)
            .map((d) => d['name'] as String)
            .toSet();

        const expectedDesktopTools = <String>{
          'get_clipboard',
          'set_clipboard',
          'get_battery_status',
          'get_storage_info',
          'get_volume',
          'set_volume',
          'control_media',
          'set_brightness',
          'open_url',
          'open_path',
          'open_system_settings',
          'get_network_info',
          'lock_device',
          'list_running_apps',
          'close_app',
          'get_screen_size',
        };

        for (final tool in expectedDesktopTools) {
          expect(names, contains(tool), reason: 'Missing Desktop tool: $tool');
        }
        expect(names, isNot(contains('toggle_flashlight')));
      },
    );
  });

  group('DeviceOperationsService Cross-Platform Tests', () {
    test(
      'Linux volume, media, brightness, storage, url, and lock commands',
      () async {
        final executed = <String>[];
        String? clipboardStore = 'initial text';

        final service = DeviceOperationsService(
          operatingSystem: 'linux',
          readClipboard: () async => clipboardStore,
          writeClipboard: (text) async {
            clipboardStore = text;
          },
          commandRunner: (exe, args) async {
            executed.add('$exe ${args.join(' ')}');
            if (exe == 'df') {
              return ProcessResult(
                1,
                0,
                'Filesystem 1K-blocks Used Available Use% Mounted on\n'
                    '/dev/nvme0n1p2 104857600 41943040 62914560 40% /\n',
                '',
              );
            }
            if (exe == 'pactl' && args.first == 'get-sink-volume') {
              return ProcessResult(
                1,
                0,
                'Volume: front-left: 42598 /  65% / -11.22 dB',
                '',
              );
            }
            if (exe == 'pactl' && args.first == 'get-sink-mute') {
              return ProcessResult(1, 0, 'Mute: no', '');
            }
            return ProcessResult(1, 0, 'ok', '');
          },
        );

        final clipRes = await service.setClipboard('copied payload');
        expect(clipRes['status'], equals('done'));
        expect(clipRes['previous_text'], equals('initial text'));
        final readRes = await service.getClipboard();
        expect(readRes['text'], equals('copied payload'));

        final storage = await service.getStorageInfo();
        expect(storage['status'], equals('done'));
        expect(storage['storage_total_gb'], equals(100.0));
        expect(storage['storage_available_gb'], equals(60.0));
        expect(storage['storage_used_percent'], equals(40.0));

        final vol = await service.getVolume();
        expect(vol['level_percent'], equals(65));
        expect(vol['is_muted'], isFalse);

        final setVol = await service.setVolume(level: 80);
        expect(setVol['status'], equals('done'));
        expect(setVol['previous_level_percent'], equals(65));
        expect(setVol['level_percent'], equals(80));

        final media = await service.controlMedia('next');
        expect(media['status'], equals('done'));
        expect(media['engine'], equals('playerctl'));

        final bright = await service.setBrightness(level: 55);
        expect(bright['status'], equals('done'));
        expect(bright['level_percent'], equals(55));

        final url = await service.openUrl('flutter.dev');
        expect(url['status'], equals('done'));
        expect(url['url'], equals('https://flutter.dev'));

        final lock = await service.lockScreen();
        expect(lock['status'], equals('locked'));
        expect(executed, contains('loginctl lock-session'));
      },
    );

    test('macOS and Windows command runners parse battery & volume cleanly', () async {
      final macOps = DeviceOperationsService(
        operatingSystem: 'macos',
        commandRunner: (exe, args) async {
          if (exe == 'pmset') {
            return ProcessResult(
              1,
              0,
              "Now drawing from 'AC Power'\n -InternalBattery-0 88%; charging",
              '',
            );
          }
          if (exe == 'osascript' && args.last.contains('output volume of')) {
            return ProcessResult(1, 0, '42\n', '');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      final macBatt = await macOps.getBatteryStatus();
      expect(macBatt['percentage'], equals(88));
      expect(macBatt['is_charging'], isTrue);

      final macVol = await macOps.getVolume();
      expect(macVol['level_percent'], equals(42));

      final winOps = DeviceOperationsService(
        operatingSystem: 'windows',
        commandRunner: (exe, args) async {
          if (exe == 'powershell' &&
              args.last.contains('Get-CimInstance Win32_Battery')) {
            return ProcessResult(1, 0, '74|2', '');
          }
          return ProcessResult(1, 0, '', '');
        },
      );

      final winBatt = await winOps.getBatteryStatus();
      expect(winBatt['percentage'], equals(74));
      expect(winBatt['is_charging'], isTrue);
    });

    test(
      'does not report failed Linux storage queries as valid metrics',
      () async {
        final service = DeviceOperationsService(
          operatingSystem: 'linux',
          commandRunner: (exe, args) async => ProcessResult(
            1,
            1,
            'Filesystem 1K-blocks Used Available Use% Mounted on\n'
                '/dev/root 1024 512 512 50% /\n',
            'df failed',
          ),
        );

        final result = await service.getStorageInfo();

        expect(result['status'], equals('error'));
      },
    );

    test(
      'does not report malformed Linux storage output as zero capacity',
      () async {
        final service = DeviceOperationsService(
          operatingSystem: 'linux',
          commandRunner: (exe, args) async => ProcessResult(
            1,
            0,
            'Filesystem 1K-blocks Used Available Use% Mounted on\n'
                '/dev/root unknown 512 unknown 50% /\n',
            '',
          ),
        );

        final result = await service.getStorageInfo();

        expect(result['status'], equals('error'));
      },
    );

    test(
      'does not report failed Windows queries as AC power or zero storage',
      () async {
        final service = DeviceOperationsService(
          operatingSystem: 'windows',
          commandRunner: (exe, args) async => ProcessResult(
            1,
            1,
            args.last.contains('Get-CimInstance Win32_Battery') ? '' : '|',
            'PowerShell query failed',
          ),
        );

        final battery = await service.getBatteryStatus();
        final storage = await service.getStorageInfo();

        expect(battery['status'], equals('error'));
        expect(storage['status'], equals('error'));
      },
    );

    test('parses valid Windows storage capacity', () async {
      final service = DeviceOperationsService(
        operatingSystem: 'windows',
        commandRunner: (exe, args) async =>
            ProcessResult(1, 0, '1073741824|3221225472', ''),
      );

      final result = await service.getStorageInfo();

      expect(result['status'], equals('done'));
      expect(result['storage_total_gb'], equals(4.0));
      expect(result['storage_available_gb'], equals(3.0));
      expect(result['storage_used_percent'], equals(25.0));
    });
  });

  group('ToolDispatcher Device Operations & Security Shield Tests', () {
    late LocalDatabase db;
    late Directory tempDir;
    late SensitiveAppGuard guard;
    String? clipboardText;
    int simulatedVolume = 50;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('zen_device_ops_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      guard = SensitiveAppGuard();
      clipboardText = 'secret-seed-before';
      simulatedVolume = 50;
    });

    tearDown(() async {
      db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    DeviceOperationsService createMockDeviceOps() {
      return DeviceOperationsService(
        operatingSystem: 'linux',
        readClipboard: () async => clipboardText,
        writeClipboard: (val) async {
          clipboardText = val;
        },
        commandRunner: (exe, args) async {
          if (exe == 'pactl' && args.first == 'get-sink-volume') {
            return ProcessResult(1, 0, 'Volume: $simulatedVolume%', '');
          }
          if (exe == 'pactl' && args.first == 'get-sink-mute') {
            return ProcessResult(1, 0, 'Mute: no', '');
          }
          if (exe == 'pactl' && args.first == 'set-sink-volume') {
            final pctArg = args.last.replaceAll('%', '');
            simulatedVolume = int.tryParse(pctArg) ?? simulatedVolume;
            return ProcessResult(1, 0, '', '');
          }
          return ProcessResult(1, 0, '', '');
        },
      );
    }

    test(
      'set_clipboard and set_volume support 1-tap undo_last reversal',
      () async {
        final dispatcher = ToolDispatcher(
          db: db,
          guard: guard,
          deviceOperations: createMockDeviceOps(),
        );

        // Copy new text and verify undo restores previous clipboard text
        final setRes = await dispatcher.dispatch(
          toolName: 'set_clipboard',
          args: {'text': 'hello world'},
        );
        expect(setRes['status'], equals('done'));
        expect(clipboardText, equals('hello world'));

        final undoClip = await dispatcher.dispatch(
          toolName: 'undo_last',
          args: {},
        );
        expect(undoClip['status'], equals('undone'));
        expect(clipboardText, equals('secret-seed-before'));

        // Adjust volume to 85% and verify undo restores 50%
        final volRes = await dispatcher.dispatch(
          toolName: 'set_volume',
          args: {'stream': 'media', 'level': 85},
        );
        expect(volRes['status'], equals('done'));
        expect(simulatedVolume, equals(85));

        final undoVol = await dispatcher.dispatch(
          toolName: 'undo_last',
          args: {},
        );
        expect(undoVol['status'], equals('undone'));
        expect(simulatedVolume, equals(50));
      },
    );

    test(
      'SensitiveAppGuard blocks get_clipboard when password manager active',
      () async {
        final dispatcher = ToolDispatcher(
          db: db,
          guard: guard,
          activePackageName: 'com.x8bit.bitwarden',
          deviceOperations: createMockDeviceOps(),
        );

        final blocked = await dispatcher.dispatch(
          toolName: 'get_clipboard',
          args: {},
        );
        expect(blocked['status'], equals('blocked'));

        // Switching away from sensitive app permits clipboard read
        dispatcher.activePackageName = 'org.mozilla.firefox';
        final allowed = await dispatcher.dispatch(
          toolName: 'get_clipboard',
          args: {},
        );
        expect(allowed['status'], equals('done'));
        expect(allowed['text'], equals('secret-seed-before'));
      },
    );
  });
}
