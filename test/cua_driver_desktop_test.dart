import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';
import 'package:device_assistant/platform/desktop/cua_driver_client.dart';
import 'package:device_assistant/platform/desktop/desktop_automation_service.dart';
import 'package:device_assistant/platform/desktop/desktop_driver.dart';

/// In-memory mock MCP transport simulating `cua-driver mcp` JSON-RPC responses.
class FakeCuaMcpTransport implements CuaMcpTransport {
  bool _running = false;
  final List<Map<String, dynamic>> recordedCalls = [];
  List<Map<String, dynamic>> mockWindows = [];
  Map<int, Map<String, dynamic>> mockWindowStates = {};
  String mockDesktopScreenshotB64 =
      base64Encode(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]));

  @override
  bool get isRunning => _running;

  @override
  Future<void> start() async {
    _running = true;
  }

  @override
  Future<void> sendNotification(
    String method,
    Map<String, dynamic> params,
  ) async {
    recordedCalls.add({'method': method, 'params': params});
  }

  @override
  Future<Map<String, dynamic>> sendRequest(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    recordedCalls.add({'method': method, 'params': params});

    if (method == 'initialize') {
      return {
        'jsonrpc': '2.0',
        'id': 1,
        'result': {
          'protocolVersion': CuaDriverClient.mcpProtocolVersion,
          'serverInfo': {'name': 'cua-driver', 'version': '0.4.0'},
          'capabilities': {
            'tools': <String, dynamic>{},
          },
        },
      };
    }

    if (method == 'tools/list') {
      return {
        'jsonrpc': '2.0',
        'id': 2,
        'result': {
          'tools': [
            {'name': 'list_windows'},
            {'name': 'get_window_state'},
            {'name': 'click'},
            {'name': 'type_text'},
            {'name': 'set_value'},
          ],
        },
      };
    }

    if (method == 'tools/call') {
      final toolName = params['name'] as String;
      final args =
          Map<String, dynamic>.from((params['arguments'] as Map?) ?? {});

      switch (toolName) {
        case 'list_windows':
          return _okJson({'windows': mockWindows});

        case 'get_window_state':
          final pid = (args['pid'] as num).toInt();
          final includeShot = args['include_screenshot'] != false;
          final state = mockWindowStates[pid] ??
              {
                'pid': pid,
                'capture_id': 'cap_$pid',
                'elements': <Map<String, dynamic>>[],
              };
          return _okJson(
            state,
            imageB64: includeShot ? mockDesktopScreenshotB64 : null,
          );

        case 'get_accessibility_tree':
          final allElements = mockWindowStates.values
              .expand((s) => (s['elements'] as List?) ?? const [])
              .toList();
          return _okJson({'elements': allElements});

        case 'get_desktop_state':
          final includeShot = args['include_screenshot'] != false;
          return _okJson(
            {
              'width': 2560,
              'height': 1440,
              'cursor': {'x': 320, 'y': 240},
            },
            imageB64: includeShot ? mockDesktopScreenshotB64 : null,
          );

        case 'click':
        case 'right_click':
        case 'double_click':
        case 'type_text':
        case 'set_value':
        case 'press_key':
        case 'hotkey':
        case 'scroll':
        case 'move':
        case 'drag':
        case 'kill_app':
          return _okJson({
            'path': args.containsKey('element_token') ? 'uia' : 'pixel',
            'verified': true,
            'effect': 'confirmed',
            'echo_args': args,
          });

        default:
          return {
            'jsonrpc': '2.0',
            'id': 99,
            'result': {
              'isError': true,
              'content': [
                {'type': 'text', 'text': 'Unknown tool: $toolName'},
              ],
            },
          };
      }
    }

    return {'jsonrpc': '2.0', 'id': 1, 'result': <String, dynamic>{}};
  }

  Map<String, dynamic> _okJson(
    Map<String, dynamic> payload, {
    String? imageB64,
  }) {
    return {
      'jsonrpc': '2.0',
      'id': 10,
      'result': {
        'isError': false,
        'content': [
          {'type': 'text', 'text': jsonEncode(payload)},
          if (imageB64 != null)
            {
              'type': 'image',
              'mimeType': 'image/jpeg',
              'data': imageB64,
            },
        ],
      },
    };
  }

  @override
  Future<void> close() async {
    _running = false;
  }
}

void main() {
  group('StdioCuaMcpTransport Real Subprocess Framing Tests', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('cua_stdio_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
        'Communicates over real stdio with both newline JSONL and Content-Length frames',
        () async {
      final serverScript = File('${tempDir.path}/mock_cua_mcp.dart');
      await serverScript.writeAsString(r'''
import 'dart:convert';
import 'dart:io';

void main() {
  stdin.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    if (line.trim().isEmpty) return;
    final req = jsonDecode(line) as Map<String, dynamic>;
    final id = req['id'];
    final method = req['method'];
    if (id == null) return; // notification

    if (method == 'initialize') {
      // Reply using newline-delimited JSON-RPC
      stdout.writeln(jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'result': {
          'protocolVersion': '2024-11-05',
          'capabilities': {},
        },
      }));
    } else if (method == 'tools/call') {
      // Reply using Content-Length HTTP-style framing
      final body = jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'result': {
          'isError': false,
          'content': [
            {
              'type': 'text',
              'text': jsonEncode({
                'path': 'atspi',
                'verified': true,
                'effect': 'confirmed',
              }),
            },
          ],
        },
      });
      final bodyBytes = utf8.encode(body);
      stdout.add(utf8.encode('Content-Length: ${bodyBytes.length}\r\n\r\n'));
      stdout.add(bodyBytes);
    }
  });
}
''');

      // Under `flutter test`, Platform.resolvedExecutable is flutter_tester,
      // not the Dart VM. Walk up to the Flutter SDK cache to find dart.
      var dartDir = File(Platform.resolvedExecutable).parent;
      String? dartExecutable;
      while (dartExecutable == null) {
        final candidate = '${dartDir.path}/dart-sdk/bin/dart';
        if (File(candidate).existsSync()) {
          dartExecutable = candidate;
        } else if (dartDir.path == dartDir.parent.path) {
          fail('Could not locate dart SDK near ${Platform.resolvedExecutable}');
        } else {
          dartDir = dartDir.parent;
        }
      }

      final transport = StdioCuaMcpTransport(
        executablePath: dartExecutable,
        arguments: [serverScript.path],
      );
      final client = CuaDriverClient(transport: transport);

      final connected = await client.initialize();
      expect(connected, isTrue);
      expect(client.isConnected, isTrue);

      final clickRes = await client.click(elementToken: 'tok_submit_btn');
      expect(clickRes.isSuccess, isTrue);
      expect(clickRes.path, equals('atspi'));
      expect(clickRes.verified, isTrue);
      expect(clickRes.effect, equals('confirmed'));

      await client.dispose();
      expect(client.isConnected, isFalse);
    });
  });

  group('CUA Driver Desktop Automation & Privacy Shield Tests', () {
    late Directory tempDir;
    late LocalDatabase db;
    late SensitiveAppGuard guard;
    late FakeCuaMcpTransport fakeTransport;
    late CuaDriverClient cuaClient;
    late DesktopAutomationService automationService;
    late DesktopDriver desktopDriver;
    late ToolDispatcher dispatcher;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('cua_dispatcher_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      guard = SensitiveAppGuard();

      fakeTransport = FakeCuaMcpTransport()
        ..mockWindows = [
          {
            'pid': 1010,
            'window_id': 'win_code',
            'app_name': 'code',
            'title': 'main.dart - Visual Studio Code',
            'visible': true,
            'minimized': false,
          },
          {
            'pid': 2020,
            'window_id': 'win_firefox',
            'app_name': 'firefox',
            'title': 'Docs - Mozilla Firefox',
            'visible': true,
            'minimized': false,
          },
          {
            'pid': 9999,
            'window_id': 'win_vault',
            'app_name': 'Bitwarden',
            'title': 'Bitwarden Password Vault',
            'visible': true,
            'minimized': true, // Minimized sensitive app
          },
        ]
        ..mockWindowStates = {
          1010: {
            'pid': 1010,
            'window_id': 'win_code',
            'capture_id': 'cap_1010',
            'elements': [
              {
                'element_token': 'el_run_tests',
                'role': 'button',
                'label': 'Run All Tests',
                'bounds': {'x': 40, 'y': 80, 'width': 120, 'height': 32},
              },
              {
                'element_token': 'el_search_input',
                'role': 'textbox',
                'label': 'Search files',
                'value': '',
              },
            ],
          },
        };

      cuaClient = CuaDriverClient(transport: fakeTransport);
      automationService = DesktopAutomationService(
        cuaClient: cuaClient,
        isDesktopOverride: true,
      );
      await automationService.initialize();

      desktopDriver = DesktopDriver.headless(
        automationService: automationService,
      );

      dispatcher = ToolDispatcher(
        db: db,
        guard: guard,
        desktopDriver: desktopDriver,
      );
    });

    tearDown(() async {
      await desktopDriver.dispose();
      db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
        'cua_list_windows returns safe windows and redacts Bitwarden/Password Vaults',
        () async {
      final res = await dispatcher.dispatch(
        toolName: 'cua_list_windows',
        args: {},
      );

      expect(res['status'], equals('done'));
      expect(res['engine'], equals('cua-driver'));
      expect(res['count'], equals(2));
      final titles = (res['windows'] as List)
          .map((w) => (w as Map)['title'].toString())
          .toList();
      expect(titles, contains('main.dart - Visual Studio Code'));
      expect(titles, contains('Docs - Mozilla Firefox'));
      expect(titles, isNot(contains('Bitwarden Password Vault')));
    });

    test(
        'cua_get_window_state retrieves native accessibility tree and blocks sensitive PIDs',
        () async {
      // Allowed background window (VS Code PID 1010)
      final okRes = await dispatcher.dispatch(
        toolName: 'cua_get_window_state',
        args: {'pid': 1010, 'include_screenshot': false},
      );
      expect(okRes['status'], equals('done'));
      final state = okRes['state'] as Map<String, dynamic>;
      expect((state['elements'] as List).length, equals(2));

      // Blocked sensitive window (Bitwarden PID 9999)
      final blockedRes = await dispatcher.dispatch(
        toolName: 'cua_get_window_state',
        args: {'pid': 9999, 'include_screenshot': true},
      );
      expect(blockedRes['status'], equals('blocked'));
      expect(blockedRes['blocked'], isTrue);
      expect(
        blockedRes['security_alert'].toString().toLowerCase(),
        contains('bitwarden'),
      );
    });

    test(
        'cua_act executes background click via element_token, label lookup, and set_value',
        () async {
      // 1. Click by element_token directly
      final tokenClick = await dispatcher.dispatch(
        toolName: 'cua_act',
        args: {
          'action': 'click',
          'element_token': 'el_run_tests',
          'pid': 1010,
        },
      );
      expect(tokenClick['status'], equals('done'));
      expect(tokenClick['path'], equals('uia'));
      expect(tokenClick['verified'], isTrue);

      // 2. Click by visible label text (resolves element_token from CUA accessibility tree)
      final textClick = await dispatcher.dispatch(
        toolName: 'cua_act',
        args: {
          'action': 'click',
          'text': 'Run All Tests',
          'pid': 1010,
        },
      );
      expect(textClick['status'], equals('done'));
      expect(textClick['path'], equals('uia'));

      // 3. Direct accessibility value mutation via set_value
      final setVal = await dispatcher.dispatch(
        toolName: 'cua_act',
        args: {
          'action': 'set_value',
          'element_token': 'el_search_input',
          'value': 'gemini_live_client.dart',
          'pid': 1010,
        },
      );
      expect(setVal['status'], equals('done'));
      expect(setVal['verified'], isTrue);
    });

    test(
        'Full-screen capture_screen blocks when a sensitive desktop window is visible on screen',
        () async {
      Uint8List? capturedBytes;
      final streamingDispatcher = ToolDispatcher(
        db: db,
        guard: guard,
        desktopDriver: desktopDriver,
        onImageCaptured: (bytes) => capturedBytes = bytes,
      );

      // While Bitwarden is minimized, full-screen capture is permitted
      final safeCapture = await streamingDispatcher.dispatch(
        toolName: 'capture_screen',
        args: {},
      );
      expect(safeCapture['status'], equals('captured'));
      expect(safeCapture['engine'], equals('cua-driver'));
      expect(capturedBytes, isNotNull);

      // Un-minimize Bitwarden onto visible desktop -> full-screen capture must be blocked!
      fakeTransport.mockWindows[2]['minimized'] = false;
      capturedBytes = null;

      final blockedCapture = await streamingDispatcher.dispatch(
        toolName: 'capture_screen',
        args: {},
      );
      expect(blockedCapture['status'], equals('blocked'));
      expect(capturedBytes, isNull);

      // Meanwhile, targeting non-sensitive VS Code (PID 1010) in background still works!
      final targetedCapture = await streamingDispatcher.dispatch(
        toolName: 'capture_screen',
        args: {'pid': 1010},
      );
      expect(targetedCapture['status'], equals('captured'));
      expect(capturedBytes, isNotNull);
    });

    test(
        'Desktop screen size, mouse, keyboard, and app close route through CUA Driver',
        () async {
      final sizeRes = await dispatcher.dispatch(
        toolName: 'get_screen_size',
        args: {},
      );
      expect(sizeRes['status'], equals('done'));
      expect(sizeRes['width'], equals(2560));
      expect(sizeRes['height'], equals(1440));

      final hotkeyRes = await dispatcher.dispatch(
        toolName: 'hotkey',
        args: {'keys': 'ctrl+shift+p', 'pid': 1010},
      );
      expect(hotkeyRes['status'], equals('done'));
      expect(hotkeyRes['engine'], equals('cua-driver'));

      final closeRes = await dispatcher.dispatch(
        toolName: 'close_app',
        args: {'identifier': 'firefox'},
      );
      expect(closeRes['status'], equals('done'));
      expect(closeRes['success'], isTrue);
    });

    test('spawn_agent permits CUA Driver desktop tools in allowed_tools',
        () async {
      final spawnRes = await dispatcher.dispatch(
        toolName: 'spawn_agent',
        args: {
          'role': 'Desktop Automator',
          'instructions': 'List open windows on the desktop',
          'allowed_tools': [
            'cua_list_windows',
            'cua_get_window_state',
            'cua_act',
          ],
          'max_steps': 1,
        },
      );
      expect(spawnRes['status'], isNot(equals('rejected')));
    });
  });
}
