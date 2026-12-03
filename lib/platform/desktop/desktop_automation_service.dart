import 'dart:io';
import 'dart:typed_data';
import 'cua_driver_client.dart';

/// Mouse button enumeration for desktop automation
enum MouseButton { left, middle, right }

/// Desktop automation service backed by **CUA Driver** (`cua-driver` MCP over `stdio`).
///
/// Provides background computer use (synthetic cursor & non-focus-stealing event routing),
/// native OS accessibility tree inspection (Windows UIA/MSAA, Linux AT-SPI) with
/// `element_token` handles, window state snapshots, and OS process fallbacks.
class DesktopAutomationService {
  static DesktopAutomationService? _instance;

  final CuaDriverClient _cuaClient;
  final bool? _platformOverride;
  bool _isInitialized = false;
  int _lastMouseX = 0;
  int _lastMouseY = 0;

  DesktopAutomationService({
    CuaDriverClient? cuaClient,
    bool? isDesktopOverride,
  })  : _cuaClient = cuaClient ?? CuaDriverClient(),
        _platformOverride = isDesktopOverride;

  static DesktopAutomationService get instance {
    _instance ??= DesktopAutomationService();
    return _instance!;
  }

  bool get _isSupportedDesktop =>
      _platformOverride ??
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  bool get isInitialized => _isInitialized;
  bool get isCuaConnected => _cuaClient.isConnected;
  CuaDriverClient get cuaClient => _cuaClient;

  /// Initializes the desktop automation backend and connects to `cua-driver mcp`.
  Future<bool> initialize() async {
    if (!_isSupportedDesktop) {
      return false;
    }
    if (_isInitialized && _cuaClient.isConnected) {
      return true;
    }

    await _cuaClient.initialize();
    _isInitialized = true;
    return true;
  }

  /// Shuts down the `cua-driver mcp` sidecar process cleanly.
  Future<void> dispose() async {
    _isInitialized = false;
    await _cuaClient.dispose();
  }

  // ── WINDOW & ACCESSIBILITY INSPECTION (CUA DRIVER) ─────────────────────────

  /// Lists all desktop windows with PID, window ID, title, app name, and bounds.
  Future<List<Map<String, dynamic>>> listWindows() async {
    if (!_isInitialized) {
      return [];
    }
    return _cuaClient.listWindows();
  }

  /// Snapshots a specific window's native accessibility tree (`element_token` nodes)
  /// and optional screenshot without stealing focus.
  Future<CuaToolResult> getWindowState({
    required int pid,
    dynamic windowId,
    bool includeScreenshot = true,
  }) async {
    if (!_isInitialized) {
      return const CuaToolResult(
        isSuccess: false,
        errorMessage: 'DesktopAutomationService is not initialized',
      );
    }
    return _cuaClient.getWindowState(
      pid: pid,
      windowId: windowId,
      includeScreenshot: includeScreenshot,
    );
  }

  /// Returns a normalized list of interactive UI elements across a target window
  /// or the entire desktop via Windows UIA / Linux AT-SPI.
  Future<List<Map<String, dynamic>>> inspectAccessibilityTree({
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return [];
    }

    final CuaToolResult res;
    if (pid != null) {
      res = await _cuaClient.getWindowState(
        pid: pid,
        windowId: windowId,
        includeScreenshot: false,
      );
    } else {
      res = await _cuaClient.getAccessibilityTree();
    }

    if (!res.isSuccess) {
      return [];
    }

    return _extractAccessibilityNodes(res.data);
  }

  List<Map<String, dynamic>> _extractAccessibilityNodes(
    Map<String, dynamic> data,
  ) {
    final nodes = <Map<String, dynamic>>[];

    void visit(dynamic raw, {int? ownerPid, dynamic ownerWindowId}) {
      if (raw is List) {
        for (final item in raw) {
          visit(item, ownerPid: ownerPid, ownerWindowId: ownerWindowId);
        }
        return;
      }
      if (raw is! Map) {
        return;
      }

      final map = Map<String, dynamic>.from(raw);
      final currentPid = (map['pid'] as num?)?.toInt() ?? ownerPid;
      final currentWindowId = map['window_id'] ?? ownerWindowId;

      final token = map['element_token'] ?? map['token'];
      final label = map['label'] ??
          map['title'] ??
          map['name'] ??
          map['text'] ??
          map['description'];
      final role = map['role'] ?? map['control_type'] ?? map['type'];

      if (token != null || label != null || role != null) {
        nodes.add({
          if (token != null) 'element_token': token.toString(),
          if (role != null) 'role': role.toString(),
          if (label != null) 'text': label.toString(),
          if (map['value'] != null) 'value': map['value'],
          if (map['bounds'] != null) 'bounds': map['bounds'],
          if (currentPid != null) 'pid': currentPid,
          if (currentWindowId != null) 'window_id': currentWindowId,
        });
      }

      for (final childKey in const [
        'elements',
        'children',
        'nodes',
        'tree',
        'windows',
        'items',
      ]) {
        if (map[childKey] != null) {
          visit(
            map[childKey],
            ownerPid: currentPid,
            ownerWindowId: currentWindowId,
          );
        }
      }
    }

    visit(data);
    return nodes;
  }

  // ── MOUSE & POINTER OPERATIONS (SYNTHETIC BACKGROUND CURSOR) ───────────────

  /// Moves CUA Driver's synthetic cursor to `(x, y)` without hijacking the physical mouse.
  Future<bool> moveMouse(
    double x,
    double y, {
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final targetX = x.round();
    final targetY = y.round();
    final res = await _cuaClient.move(
      x: targetX,
      y: targetY,
      pid: pid,
      windowId: windowId,
    );
    if (res.isSuccess) {
      _lastMouseX = targetX;
      _lastMouseY = targetY;
    }
    return res.isSuccess;
  }

  /// Gets the last tracked synthetic cursor position or queries desktop state.
  Future<Map<String, int>?> getMousePosition() async {
    if (!_isInitialized) {
      return null;
    }
    final state = await _cuaClient.getDesktopState(includeScreenshot: false);
    if (state.isSuccess) {
      final cursor = state.data['cursor'] ?? state.data['pointer'];
      if (cursor is Map) {
        final cx = (cursor['x'] as num?)?.toInt();
        final cy = (cursor['y'] as num?)?.toInt();
        if (cx != null && cy != null) {
          _lastMouseX = cx;
          _lastMouseY = cy;
          return {'x': cx, 'y': cy};
        }
      }
    }
    return {'x': _lastMouseX, 'y': _lastMouseY};
  }

  /// Clicks via `element_token` (background-safe) or `(x, y)` coordinates.
  Future<bool> clickMouse({
    MouseButton button = MouseButton.left,
    String? elementToken,
    double? x,
    double? y,
    String? modifier,
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final targetX = x?.round() ?? (elementToken == null ? _lastMouseX : null);
    final targetY = y?.round() ?? (elementToken == null ? _lastMouseY : null);
    final btnStr = button == MouseButton.right
        ? 'right'
        : button == MouseButton.middle
            ? 'middle'
            : 'left';

    final res = await _cuaClient.click(
      elementToken: elementToken,
      x: targetX,
      y: targetY,
      button: btnStr,
      modifier: modifier,
      pid: pid,
      windowId: windowId,
    );
    if (res.isSuccess && targetX != null && targetY != null) {
      _lastMouseX = targetX;
      _lastMouseY = targetY;
    }
    return res.isSuccess;
  }

  /// Clicks a UI element by `elementToken` or by matching its visible label in the accessibility tree.
  Future<CuaToolResult> clickElement({
    String? elementToken,
    String? text,
    String? role,
    int? pid,
    dynamic windowId,
    String button = 'left',
    String? modifier,
  }) async {
    if (!_isInitialized) {
      return const CuaToolResult(
        isSuccess: false,
        errorMessage: 'DesktopAutomationService is not initialized',
      );
    }

    String? resolvedToken = elementToken;
    int? resolvedPid = pid;
    dynamic resolvedWindowId = windowId;

    if ((resolvedToken == null || resolvedToken.isEmpty) &&
        text != null &&
        text.trim().isNotEmpty) {
      final needle = text.trim().toLowerCase();
      final roleFilter = role?.trim().toLowerCase();
      final nodes = await inspectAccessibilityTree(
        pid: pid,
        windowId: windowId,
      );

      Map<String, dynamic>? match;
      for (final node in nodes) {
        final token = node['element_token']?.toString();
        if (token == null || token.isEmpty) {
          continue;
        }
        final nodeText = (node['text'] ?? '').toString().toLowerCase();
        final nodeRole = (node['role'] ?? '').toString().toLowerCase();
        if (roleFilter != null &&
            roleFilter.isNotEmpty &&
            !nodeRole.contains(roleFilter)) {
          continue;
        }
        if (nodeText == needle) {
          match = node;
          break;
        }
        if (match == null && nodeText.contains(needle)) {
          match = node;
        }
      }

      if (match == null) {
        return CuaToolResult(
          isSuccess: false,
          errorMessage:
              'Element matching "$text" was not found in CUA accessibility tree',
        );
      }

      resolvedToken = match['element_token']?.toString();
      resolvedPid ??= (match['pid'] as num?)?.toInt();
      resolvedWindowId ??= match['window_id'];
    }

    if (resolvedToken == null || resolvedToken.isEmpty) {
      return const CuaToolResult(
        isSuccess: false,
        errorMessage:
            'Either element_token or text is required to click element',
      );
    }

    return _cuaClient.click(
      elementToken: resolvedToken,
      button: button,
      modifier: modifier,
      pid: resolvedPid,
      windowId: resolvedWindowId,
    );
  }

  /// Double-clicks via `element_token` or `(x, y)` coordinates.
  Future<bool> doubleClick({
    MouseButton button = MouseButton.left,
    String? elementToken,
    double? x,
    double? y,
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final targetX = x?.round() ?? (elementToken == null ? _lastMouseX : null);
    final targetY = y?.round() ?? (elementToken == null ? _lastMouseY : null);
    final res = await _cuaClient.doubleClick(
      elementToken: elementToken,
      x: targetX,
      y: targetY,
      pid: pid,
      windowId: windowId,
    );
    return res.isSuccess;
  }

  /// Press mouse button via CUA Driver `mouse_down` / `click`.
  Future<bool> pressMouse({MouseButton button = MouseButton.left}) async {
    if (!_isInitialized) {
      return false;
    }
    final btnStr = button == MouseButton.right
        ? 'right'
        : button == MouseButton.middle
            ? 'middle'
            : 'left';
    final res = await _cuaClient.callTool('mouse_down', {
      'button': btnStr,
      'x': _lastMouseX,
      'y': _lastMouseY,
    });
    return res.isSuccess;
  }

  /// Release mouse button via CUA Driver `mouse_up`.
  Future<bool> releaseMouse({MouseButton button = MouseButton.left}) async {
    if (!_isInitialized) {
      return false;
    }
    final btnStr = button == MouseButton.right
        ? 'right'
        : button == MouseButton.middle
            ? 'middle'
            : 'left';
    final res = await _cuaClient.callTool('mouse_up', {
      'button': btnStr,
      'x': _lastMouseX,
      'y': _lastMouseY,
    });
    return res.isSuccess;
  }

  /// Scrolls mouse wheel / trackpad over an `element_token` or coordinate.
  Future<bool> scrollMouse({
    required int deltaX,
    required int deltaY,
    String? elementToken,
    double? x,
    double? y,
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.scroll(
      deltaX: deltaX,
      deltaY: deltaY,
      elementToken: elementToken,
      x: x?.round(),
      y: y?.round(),
      pid: pid,
      windowId: windowId,
    );
    return res.isSuccess;
  }

  /// Drags synthetic pointer from `(startX, startY)` to `(endX, endY)`.
  Future<bool> dragMouse({
    required double startX,
    required double startY,
    required double endX,
    required double endY,
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.drag(
      startX: startX.round(),
      startY: startY.round(),
      endX: endX.round(),
      endY: endY.round(),
      pid: pid,
      windowId: windowId,
    );
    if (res.isSuccess) {
      _lastMouseX = endX.round();
      _lastMouseY = endY.round();
    }
    return res.isSuccess;
  }

  // ── KEYBOARD & DIRECT VALUE MUTATION ───────────────────────────────────────

  /// Types text into the targeted `element_token` or active window in the background.
  Future<bool> typeText(
    String text, {
    String? elementToken,
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.typeText(
      text: text,
      elementToken: elementToken,
      pid: pid,
      windowId: windowId,
    );
    return res.isSuccess;
  }

  /// Directly sets a UI control's value via UIA / AT-SPI (`set_value`).
  Future<bool> setElementValue(
    String elementToken,
    dynamic value, {
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.setValue(
      elementToken: elementToken,
      value: value,
      pid: pid,
      windowId: windowId,
    );
    return res.isSuccess;
  }

  /// Sends a single key press (e.g. `Return`, `Tab`, `Escape`).
  Future<bool> pressKey(
    String key, {
    String? modifier,
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.pressKey(
      key: key,
      modifier: modifier,
      pid: pid,
      windowId: windowId,
    );
    return res.isSuccess;
  }

  /// Sends a key combination (e.g. `ctrl+c`, `alt+tab`, `ctrl+shift+s`).
  Future<bool> hotkey(
    String keys, {
    int? pid,
    dynamic windowId,
  }) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.hotkey(
      keys: keys,
      pid: pid,
      windowId: windowId,
    );
    return res.isSuccess;
  }

  /// Holds down a key via CUA Driver `key_down`.
  Future<bool> pressKeyDown(String key) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.callTool('key_down', {'key': key});
    return res.isSuccess;
  }

  /// Releases a held key via CUA Driver `key_up`.
  Future<bool> releaseKey(String key) async {
    if (!_isInitialized) {
      return false;
    }
    final res = await _cuaClient.callTool('key_up', {'key': key});
    return res.isSuccess;
  }

  // ── SCREEN & DISPLAY OPERATIONS ────────────────────────────────────────────

  /// Queries display dimensions via `cua-driver` `get_desktop_state` with OS fallbacks.
  Future<Map<String, int>?> getScreenSize() async {
    if (!_isInitialized) {
      return null;
    }

    final state = await _cuaClient.getDesktopState(includeScreenshot: false);
    if (state.isSuccess) {
      final width = _extractInt(state.data, ['width', 'screen_width']);
      final height = _extractInt(state.data, ['height', 'screen_height']);
      if (width != null && height != null && width > 0 && height > 0) {
        return {'width': width, 'height': height};
      }
      final display = state.data['display'] ?? state.data['bounds'];
      if (display is Map) {
        final dw = (display['width'] as num?)?.toInt();
        final dh = (display['height'] as num?)?.toInt();
        if (dw != null && dh != null && dw > 0 && dh > 0) {
          return {'width': dw, 'height': dh};
        }
      }
    }

    // Fallback probe on Linux (`xdpyinfo` / `xrandr`) or Windows (PowerShell SystemInformation)
    try {
      if (Platform.isLinux) {
        final res = await Process.run('xdpyinfo', []);
        if (res.exitCode == 0) {
          final match = RegExp(r'dimensions:\s+(\d+)x(\d+)\s+pixels')
              .firstMatch(res.stdout as String);
          if (match != null) {
            return {
              'width': int.parse(match.group(1)!),
              'height': int.parse(match.group(2)!),
            };
          }
        }
      } else if (Platform.isWindows) {
        final res = await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          'Add-Type -AssemblyName System.Windows.Forms; '
              '[System.Windows.Forms.Screen]::PrimaryScreen.Bounds | '
              r'ForEach-Object { "$($_.Width)x$($_.Height)" }',
        ]);
        if (res.exitCode == 0) {
          final match = RegExp(r'(\d+)x(\d+)')
              .firstMatch((res.stdout as String).trim());
          if (match != null) {
            return {
              'width': int.parse(match.group(1)!),
              'height': int.parse(match.group(2)!),
            };
          }
        }
      }
    } catch (_) {}

    return null;
  }

  int? _extractInt(Map<String, dynamic> map, List<String> keys) {
    for (final k in keys) {
      final val = map[k];
      if (val is num) {
        return val.toInt();
      }
    }
    return null;
  }

  /// Captures a window screenshot (when `pid` is provided) or full-display screenshot via `cua-driver`.
  Future<Uint8List?> captureScreen({int? pid, dynamic windowId}) async {
    if (!_isInitialized) {
      return null;
    }

    if (pid != null) {
      final winRes = await _cuaClient.getWindowState(
        pid: pid,
        windowId: windowId,
        includeScreenshot: true,
      );
      if (winRes.isSuccess && winRes.screenshotBytes != null) {
        return winRes.screenshotBytes;
      }
    }

    final deskRes = await _cuaClient.getDesktopState(includeScreenshot: true);
    if (deskRes.isSuccess && deskRes.screenshotBytes != null) {
      return deskRes.screenshotBytes;
    }
    return null;
  }

  // ── APPLICATION LIFECYCLE MANAGEMENT ───────────────────────────────────────

  /// Launches an application by command, desktop ID, or path.
  Future<bool> launchApp(String pathOrCommand) async {
    if (!_isInitialized) {
      return false;
    }

    // Try CUA Driver `launch_app` first if supported by the installed version
    if (_cuaClient.isConnected) {
      final cuaRes = await _cuaClient.callTool('launch_app', {
        'app': pathOrCommand,
      });
      if (cuaRes.isSuccess) {
        return true;
      }
    }

    try {
      if (Platform.isWindows) {
        await Process.run(
          'cmd',
          ['/c', 'start', '', pathOrCommand],
          runInShell: true,
        );
      } else if (Platform.isMacOS) {
        await Process.run('open', [pathOrCommand]);
      } else if (Platform.isLinux) {
        await Process.start(
          'xdg-open',
          [pathOrCommand],
          mode: ProcessStartMode.detached,
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Returns running desktop applications, enriched with window titles and PIDs via `cua-driver`.
  Future<List<Map<String, String>>> getRunningApps() async {
    if (!_isInitialized) {
      return [];
    }

    // Prefer structured window & process listing from CUA Driver
    final windows = await _cuaClient.listWindows();
    if (windows.isNotEmpty) {
      final apps = <Map<String, String>>[];
      for (final win in windows) {
        final appName = (win['app_name'] ??
                win['process_name'] ??
                win['owner'] ??
                win['name'] ??
                win['title'] ??
                '')
            .toString()
            .trim();
        if (appName.isEmpty) {
          continue;
        }
        apps.add({
          'name': appName,
          if (win['pid'] != null) 'pid': win['pid'].toString(),
          if (win['window_id'] != null)
            'window_id': win['window_id'].toString(),
          if (win['title'] != null) 'title': win['title'].toString(),
        });
      }
      if (apps.isNotEmpty) {
        return apps;
      }
    }

    // Fallback to OS process table
    try {
      final apps = <Map<String, String>>[];
      if (Platform.isWindows) {
        final result = await Process.run('tasklist', ['/fo', 'csv']);
        if (result.exitCode == 0) {
          final lines = (result.stdout as String).split('\n');
          for (final line in lines.skip(1)) {
            if (line.isNotEmpty) {
              final parts = line.split(',');
              if (parts.isNotEmpty) {
                final name = parts[0].replaceAll('"', '').trim();
                if (name.isNotEmpty) {
                  apps.add({
                    'name': name,
                    'pid': parts.length > 1
                        ? parts[1].replaceAll('"', '').trim()
                        : '',
                  });
                }
              }
            }
          }
        }
      } else if (Platform.isMacOS || Platform.isLinux) {
        final result = await Process.run('ps', ['-ax', '-o', 'pid=,comm=']);
        if (result.exitCode == 0) {
          final lines = (result.stdout as String).split('\n');
          for (final line in lines) {
            final trimmed = line.trim();
            if (trimmed.isEmpty) {
              continue;
            }
            final match = RegExp(r'^(\d+)\s+(.+)$').firstMatch(trimmed);
            if (match != null) {
              final pid = match.group(1)!;
              final name = match.group(2)!.trim();
              if (name.isNotEmpty &&
                  !name.startsWith('[') &&
                  !name.startsWith('.')) {
                apps.add({'name': name, 'pid': pid});
              }
            }
          }
        }
      }
      return apps;
    } catch (_) {
      return [];
    }
  }

  /// Closes an application by PID or process/window name via CUA Driver `kill_app` (with OS fallback).
  Future<bool> closeApp(String identifier) async {
    if (!_isInitialized) {
      return false;
    }

    final cleanId = identifier.trim();
    if (cleanId.isEmpty) {
      return false;
    }

    // 1. Direct numeric PID via `cua-driver` `kill_app`
    final parsedPid = int.tryParse(cleanId);
    if (parsedPid != null && _cuaClient.isConnected) {
      final killRes = await _cuaClient.killApp(pid: parsedPid);
      if (killRes.isSuccess) {
        return true;
      }
    }

    // 2. Match window title or app_name in `list_windows` -> `kill_app`
    if (_cuaClient.isConnected) {
      final needle = cleanId.toLowerCase();
      final windows = await _cuaClient.listWindows();
      for (final win in windows) {
        final appName = (win['app_name'] ?? win['process_name'] ?? '')
            .toString()
            .toLowerCase();
        final title = (win['title'] ?? '').toString().toLowerCase();
        final winPid = (win['pid'] as num?)?.toInt();
        if (winPid != null &&
            (appName.contains(needle) || title.contains(needle))) {
          final killRes = await _cuaClient.killApp(pid: winPid);
          if (killRes.isSuccess) {
            return true;
          }
        }
      }
    }

    // 3. OS-level fallback
    try {
      if (Platform.isWindows) {
        if (parsedPid != null) {
          final res =
              await Process.run('taskkill', ['/PID', '$parsedPid', '/F']);
          return res.exitCode == 0;
        }
        final res = await Process.run('taskkill', ['/IM', cleanId, '/F']);
        return res.exitCode == 0;
      } else if (Platform.isMacOS || Platform.isLinux) {
        if (parsedPid != null) {
          final res = await Process.run('kill', ['-9', '$parsedPid']);
          return res.exitCode == 0;
        }
        final res = await Process.run('pkill', ['-f', cleanId]);
        return res.exitCode == 0;
      }
      return false;
    } catch (_) {
      return false;
    }
  }
}
