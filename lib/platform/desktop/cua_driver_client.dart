import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Result returned from a `cua-driver` MCP tool invocation.
class CuaToolResult {
  final bool isSuccess;
  final Map<String, dynamic> data;
  final Uint8List? screenshotBytes;
  final String? errorMessage;

  const CuaToolResult({
    required this.isSuccess,
    this.data = const {},
    this.screenshotBytes,
    this.errorMessage,
  });

  /// Routing tier reported by `cua-driver` (e.g. `ax`, `msaa`, `uia`, `atspi`, `pixel`, `X11`).
  String? get path => data['path']?.toString();

  /// Whether `cua-driver` verified the UI mutation via the accessibility tree.
  bool get verified => data['verified'] == true;

  /// Effect status reported by `cua-driver` (`confirmed`, `unverifiable`, `suspected_noop`).
  String? get effect => data['effect']?.toString();
}

/// Transport interface for communicating with `cua-driver mcp` over JSON-RPC 2.0.
abstract class CuaMcpTransport {
  bool get isRunning;

  Future<void> start();

  Future<Map<String, dynamic>> sendRequest(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 15),
  });

  Future<void> sendNotification(String method, Map<String, dynamic> params);

  Future<void> close();
}

/// Standard `stdio` JSON-RPC 2.0 transport spawning `cua-driver mcp`.
///
/// Supports both newline-delimited JSON-RPC messages (standard MCP stdio)
/// and `Content-Length` framed messages transparently.
class StdioCuaMcpTransport implements CuaMcpTransport {
  final String executablePath;
  final List<String> arguments;
  final Map<String, String>? environment;

  Process? _process;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  final List<int> _readBuffer = <int>[];
  final List<String> _recentStderr = <String>[];
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  int _nextId = 1;

  StdioCuaMcpTransport({
    required this.executablePath,
    this.arguments = const ['mcp'],
    this.environment,
  });

  @override
  bool get isRunning => _process != null;

  List<String> get recentStderr => List.unmodifiable(_recentStderr);

  @override
  Future<void> start() async {
    if (_process != null) {
      return;
    }

    final proc = await Process.start(
      executablePath,
      arguments,
      environment: environment,
    );
    _process = proc;

    _stdoutSub = proc.stdout.listen(
      _onStdoutChunk,
      onError: (Object error) {
        _failAllPending('cua-driver stdout error: $error');
      },
      onDone: () {
        _process = null;
        _failAllPending(
          'cua-driver mcp process exited unexpectedly'
          '${_recentStderr.isNotEmpty ? ": ${_recentStderr.last}" : ""}',
        );
      },
    );

    _stderrSub = proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) {
        _recentStderr.add(trimmed);
        if (_recentStderr.length > 20) {
          _recentStderr.removeAt(0);
        }
      }
    });
  }

  void _onStdoutChunk(List<int> chunk) {
    _readBuffer.addAll(chunk);
    _drainReadBuffer();
  }

  void _drainReadBuffer() {
    while (_readBuffer.isNotEmpty) {
      // Skip leading CR/LF whitespace between frames
      while (_readBuffer.isNotEmpty &&
          (_readBuffer.first == 10 ||
              _readBuffer.first == 13 ||
              _readBuffer.first == 32 ||
              _readBuffer.first == 9)) {
        _readBuffer.removeAt(0);
      }
      if (_readBuffer.isEmpty) {
        return;
      }

      // Case 1: Content-Length header framing (starts with 'C' / 'c')
      if (_readBuffer.first == 67 || _readBuffer.first == 99) {
        final headerEnd = _findHeaderSeparator(_readBuffer);
        if (headerEnd == -1) {
          // Wait for complete header
          return;
        }
        final headerStr = utf8.decode(
          _readBuffer.sublist(0, headerEnd),
          allowMalformed: true,
        );
        final match = RegExp(
          r'content-length:\s*(\d+)',
          caseSensitive: false,
        ).firstMatch(headerStr);
        if (match != null) {
          final contentLength = int.parse(match.group(1)!);
          final bodyStart = headerEnd + 4; // skip \r\n\r\n
          if (_readBuffer.length < bodyStart + contentLength) {
            // Wait for full payload bytes
            return;
          }
          final payloadBytes =
              _readBuffer.sublist(bodyStart, bodyStart + contentLength);
          _readBuffer.removeRange(0, bodyStart + contentLength);
          _handleJsonPayload(utf8.decode(payloadBytes, allowMalformed: true));
          continue;
        }
      }

      // Case 2: Newline-delimited JSON-RPC (standard MCP stdio)
      final newlineIdx = _readBuffer.indexOf(10); // '\n'
      if (newlineIdx == -1) {
        return;
      }
      final lineBytes = _readBuffer.sublist(0, newlineIdx);
      _readBuffer.removeRange(0, newlineIdx + 1);
      final line = utf8.decode(lineBytes, allowMalformed: true).trim();
      if (line.isNotEmpty) {
        _handleJsonPayload(line);
      }
    }
  }

  int _findHeaderSeparator(List<int> bytes) {
    for (var i = 0; i <= bytes.length - 4; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  void _handleJsonPayload(String rawJson) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map<String, dynamic>) {
        return;
      }
      final rawId = decoded['id'];
      final int? id = rawId is int
          ? rawId
          : (rawId is String ? int.tryParse(rawId) : null);
      if (id != null && _pending.containsKey(id)) {
        final completer = _pending.remove(id)!;
        if (!completer.isCompleted) {
          completer.complete(decoded);
        }
      }
    } catch (_) {
      // Ignore non-JSON diagnostic lines
    }
  }

  void _failAllPending(String message) {
    final entries = _pending.values.toList();
    _pending.clear();
    for (final completer in entries) {
      if (!completer.isCompleted) {
        completer.completeError(StateError(message));
      }
    }
  }

  @override
  Future<Map<String, dynamic>> sendRequest(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (_process == null) {
      await start();
    }
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;

    final payload = jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    });

    try {
      _process!.stdin.writeln(payload);
      await _process!.stdin.flush();
    } catch (e) {
      _pending.remove(id);
      rethrow;
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException(
          'cua-driver MCP request "$method" timed out after ${timeout.inSeconds}s',
          timeout,
        );
      },
    );
  }

  @override
  Future<void> sendNotification(
    String method,
    Map<String, dynamic> params,
  ) async {
    if (_process == null) {
      return;
    }
    final payload = jsonEncode({
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    });
    _process!.stdin.writeln(payload);
    await _process!.stdin.flush();
  }

  @override
  Future<void> close() async {
    _failAllPending('cua-driver MCP transport closed');
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;

    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        await proc.stdin.close();
      } catch (_) {}
      proc.kill();
    }
  }
}

/// Cross-platform client for **CUA Driver** (`cua-driver`) on Linux & Windows.
///
/// Communicates with `cua-driver mcp` over `stdio` JSON-RPC 2.0 to provide:
/// - Background computer use (synthetic cursor & non-focus-stealing input routing)
/// - Native OS accessibility trees (Windows UIA/MSAA, Linux AT-SPI) with `element_token` handles
/// - Targeted window & full-desktop visual state snapshots
class CuaDriverClient {
  static const String mcpProtocolVersion = '2024-11-05';

  final String? executableOverride;
  CuaMcpTransport? _transport;
  final CuaMcpTransport? _injectedTransport;
  String? _resolvedExecutable;
  bool _isConnected = false;

  CuaDriverClient({
    this.executableOverride,
    CuaMcpTransport? transport,
  }) : _injectedTransport = transport;

  bool get isConnected => _isConnected && (_transport?.isRunning ?? false);
  String? get resolvedExecutable => _resolvedExecutable;

  /// Resolves the `cua-driver` binary path across Linux and Windows installations.
  static Future<String?> resolveExecutablePath({String? overridePath}) async {
    if (overridePath != null && overridePath.trim().isNotEmpty) {
      final f = File(overridePath.trim());
      if (await f.exists()) {
        return f.path;
      }
    }

    final envOverride = Platform.environment['CUA_DRIVER_PATH'];
    if (envOverride != null && envOverride.trim().isNotEmpty) {
      final f = File(envOverride.trim());
      if (await f.exists()) {
        return f.path;
      }
    }

    final binaryName = Platform.isWindows ? 'cua-driver.exe' : 'cua-driver';
    final sep = Platform.pathSeparator;
    final candidates = <String>[];

    // 1. Bundled sidecar next to the running Flutter desktop executable
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      candidates.add('$exeDir$sep$binaryName');
      candidates.add('$exeDir${sep}bin$sep$binaryName');
      candidates.add('$exeDir${sep}data${sep}bin$sep$binaryName');
    } catch (_) {}

    // 2. Standard per-OS CUA Driver install locations
    if (Platform.isWindows) {
      final userProfile = Platform.environment['USERPROFILE'];
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (userProfile != null && userProfile.isNotEmpty) {
        candidates.add('$userProfile\\.cua\\bin\\$binaryName');
        candidates.add('$userProfile\\.cargo\\bin\\$binaryName');
      }
      if (localAppData != null && localAppData.isNotEmpty) {
        candidates.add('$localAppData\\cua\\bin\\$binaryName');
        candidates.add('$localAppData\\Programs\\cua\\$binaryName');
      }
    } else if (Platform.isLinux || Platform.isMacOS) {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        candidates.add('$home/.cua/bin/$binaryName');
        candidates.add('$home/.local/bin/$binaryName');
        candidates.add('$home/.cargo/bin/$binaryName');
      }
      candidates.add('/usr/lib/zen-ai/$binaryName');
      candidates.add('/usr/local/bin/$binaryName');
      candidates.add('/usr/bin/$binaryName');
    }

    for (final path in candidates) {
      if (await File(path).exists()) {
        return path;
      }
    }

    // 3. Probe system PATH via `where` (Windows) or `which` (Linux/macOS)
    try {
      final lookupCmd = Platform.isWindows ? 'where' : 'which';
      final result = await Process.run(lookupCmd, [binaryName]);
      if (result.exitCode == 0) {
        final firstLine = (result.stdout as String)
            .split(RegExp(r'\r?\n'))
            .map((s) => s.trim())
            .firstWhere((s) => s.isNotEmpty, orElse: () => '');
        if (firstLine.isNotEmpty && await File(firstLine).exists()) {
          return firstLine;
        }
      }
    } catch (_) {}

    return null;
  }

  /// Starts `cua-driver mcp` and completes the MCP JSON-RPC initialization handshake.
  Future<bool> initialize() async {
    if (isConnected) {
      return true;
    }

    try {
      if (_injectedTransport != null) {
        _transport = _injectedTransport;
        _resolvedExecutable = executableOverride ?? 'injected-cua-driver';
      } else {
        final bin =
            await resolveExecutablePath(overridePath: executableOverride);
        if (bin == null) {
          _isConnected = false;
          return false;
        }
        _resolvedExecutable = bin;
        _transport = StdioCuaMcpTransport(executablePath: bin);
      }

      await _transport!.start();

      final initResponse = await _transport!.sendRequest(
        'initialize',
        {
          'protocolVersion': mcpProtocolVersion,
          'capabilities': <String, dynamic>{},
          'clientInfo': {
            'name': 'device_assistant',
            'version': '1.0.0',
          },
        },
        timeout: const Duration(seconds: 10),
      );

      if (initResponse.containsKey('error')) {
        await dispose();
        return false;
      }

      await _transport!.sendNotification(
        'notifications/initialized',
        <String, dynamic>{},
      );

      _isConnected = true;
      return true;
    } catch (_) {
      _isConnected = false;
      try {
        await _transport?.close();
      } catch (_) {}
      _transport = null;
      return false;
    }
  }

  /// Ensures transport is connected (reconnecting automatically if sidecar exited).
  Future<bool> _ensureConnected() async {
    if (isConnected) {
      return true;
    }
    _isConnected = false;
    if (_injectedTransport == null) {
      _transport = null;
    }
    return initialize();
  }

  /// Lists MCP tools exposed by `cua-driver`.
  Future<List<Map<String, dynamic>>> listTools() async {
    if (!await _ensureConnected()) {
      return [];
    }
    try {
      final res = await _transport!.sendRequest('tools/list', {});
      final result = res['result'];
      if (result is Map<String, dynamic> && result['tools'] is List) {
        return (result['tools'] as List)
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  /// Invokes a `cua-driver` MCP tool and parses structured JSON + base64 screenshots.
  Future<CuaToolResult> callTool(
    String toolName,
    Map<String, dynamic> arguments, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!await _ensureConnected()) {
      return const CuaToolResult(
        isSuccess: false,
        errorMessage:
            'CUA Driver is not available. Install cua-driver on Linux/Windows or set CUA_DRIVER_PATH.',
      );
    }

    try {
      // Strip null entries so optional parameters are omitted cleanly
      final cleanArgs = <String, dynamic>{};
      arguments.forEach((key, value) {
        if (value != null) {
          cleanArgs[key] = value;
        }
      });

      final rpcResponse = await _transport!.sendRequest(
        'tools/call',
        {
          'name': toolName,
          'arguments': cleanArgs,
        },
        timeout: timeout,
      );

      if (rpcResponse['error'] != null) {
        final err = rpcResponse['error'];
        final msg = err is Map ? err['message']?.toString() : err.toString();
        return CuaToolResult(
          isSuccess: false,
          errorMessage: msg ?? 'cua-driver RPC error calling $toolName',
        );
      }

      final result = rpcResponse['result'];
      if (result is! Map<String, dynamic>) {
        return const CuaToolResult(
          isSuccess: false,
          errorMessage: 'Malformed MCP tool response from cua-driver',
        );
      }

      final isError = result['isError'] == true;
      final parsedData = <String, dynamic>{};
      Uint8List? screenshotBytes;
      final textMessages = <String>[];

      if (result['structuredContent'] is Map) {
        parsedData.addAll(
          Map<String, dynamic>.from(result['structuredContent'] as Map),
        );
      }

      final contentList = result['content'];
      if (contentList is List) {
        for (final item in contentList) {
          if (item is! Map) {
            continue;
          }
          final type = item['type']?.toString();
          if (type == 'image' && item['data'] is String) {
            screenshotBytes ??= _tryDecodeBase64Image(item['data'] as String);
          } else if (type == 'text' && item['text'] is String) {
            final text = (item['text'] as String).trim();
            if (text.isEmpty) {
              continue;
            }
            textMessages.add(text);
            try {
              final decoded = jsonDecode(text);
              if (decoded is Map<String, dynamic>) {
                parsedData.addAll(decoded);
              } else if (decoded is List) {
                parsedData['items'] = decoded;
              }
            } catch (_) {
              parsedData.putIfAbsent('message', () => text);
            }
          }
        }
      }

      // Extract embedded base64 screenshot if returned inside JSON fields
      if (screenshotBytes == null) {
        final rawB64 = parsedData['screenshot'] ??
            parsedData['screenshot_base64'] ??
            parsedData['image'];
        if (rawB64 is String && rawB64.isNotEmpty) {
          screenshotBytes = _tryDecodeBase64Image(rawB64);
        }
      }

      if (isError || parsedData['error'] != null) {
        final errMsg = parsedData['error']?.toString() ??
            (textMessages.isNotEmpty
                ? textMessages.join('\n')
                : 'Tool "$toolName" reported an error');
        return CuaToolResult(
          isSuccess: false,
          data: parsedData,
          screenshotBytes: screenshotBytes,
          errorMessage: errMsg,
        );
      }

      return CuaToolResult(
        isSuccess: true,
        data: parsedData,
        screenshotBytes: screenshotBytes,
      );
    } catch (e) {
      return CuaToolResult(
        isSuccess: false,
        errorMessage: 'Failed to invoke cua-driver tool "$toolName": $e',
      );
    }
  }

  Uint8List? _tryDecodeBase64Image(String raw) {
    try {
      final cleaned =
          raw.contains(',') ? raw.split(',').last.trim() : raw.trim();
      return base64Decode(cleaned);
    } catch (_) {
      return null;
    }
  }

  // ── WINDOW & ACCESSIBILITY OBSERVATION TOOLS ───────────────────────────────

  /// Lists visible and background windows across running desktop processes.
  Future<List<Map<String, dynamic>>> listWindows() async {
    final res = await callTool('list_windows', {});
    if (!res.isSuccess) {
      return [];
    }
    final rawList = res.data['windows'] ?? res.data['items'];
    if (rawList is List) {
      return rawList
          .whereType<Map>()
          .map((w) => Map<String, dynamic>.from(w))
          .toList();
    }
    return [];
  }

  /// Captures a window's native accessibility tree (`element_token` nodes) and optional screenshot.
  Future<CuaToolResult> getWindowState({
    required int pid,
    dynamic windowId,
    bool includeScreenshot = true,
  }) {
    return callTool('get_window_state', {
      'pid': pid,
      if (windowId != null) 'window_id': windowId,
      'include_screenshot': includeScreenshot,
    });
  }

  /// Captures a lightweight desktop-wide accessibility hierarchy without screenshot overhead.
  Future<CuaToolResult> getAccessibilityTree() {
    return callTool('get_accessibility_tree', {});
  }

  /// Captures full display desktop state and screenshot.
  Future<CuaToolResult> getDesktopState({bool includeScreenshot = true}) {
    return callTool('get_desktop_state', {
      'include_screenshot': includeScreenshot,
    });
  }

  /// Crops a high-resolution region `(x1, y1)` to `(x2, y2)` of a window or screen.
  Future<CuaToolResult> zoom({
    required int x1,
    required int y1,
    required int x2,
    required int y2,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('zoom', {
      'x1': x1,
      'y1': y1,
      'x2': x2,
      'y2': y2,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  // ── BACKGROUND INPUT & INTERACTION TOOLS ───────────────────────────────────

  /// Clicks an element via `element_token` (background-safe) or `(x, y)` coordinates.
  Future<CuaToolResult> click({
    String? elementToken,
    int? x,
    int? y,
    String button = 'left',
    String? modifier,
    int? pid,
    dynamic windowId,
  }) {
    final normalizedBtn = button.toLowerCase();
    final toolName = normalizedBtn == 'right' ? 'right_click' : 'click';
    return callTool(toolName, {
      if (elementToken != null && elementToken.isNotEmpty)
        'element_token': elementToken,
      if (x != null) 'x': x,
      if (y != null) 'y': y,
      if (normalizedBtn == 'middle') 'button': 'middle',
      if (modifier != null && modifier.isNotEmpty) 'modifier': modifier,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Double-clicks an element via `element_token` or `(x, y)` coordinates.
  Future<CuaToolResult> doubleClick({
    String? elementToken,
    int? x,
    int? y,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('double_click', {
      if (elementToken != null && elementToken.isNotEmpty)
        'element_token': elementToken,
      if (x != null) 'x': x,
      if (y != null) 'y': y,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Moves CUA Driver's synthetic cursor without hijacking the user's hardware mouse.
  Future<CuaToolResult> move({
    required int x,
    required int y,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('move', {
      'x': x,
      'y': y,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Performs a drag gesture from `(startX, startY)` to `(endX, endY)`.
  Future<CuaToolResult> drag({
    required int startX,
    required int startY,
    required int endX,
    required int endY,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('drag', {
      'start_x': startX,
      'start_y': startY,
      'end_x': endX,
      'end_y': endY,
      'x1': startX,
      'y1': startY,
      'x2': endX,
      'y2': endY,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Scrolls a target window/element or coordinate location.
  Future<CuaToolResult> scroll({
    int deltaX = 0,
    int deltaY = 0,
    String? elementToken,
    int? x,
    int? y,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('scroll', {
      'delta_x': deltaX,
      'delta_y': deltaY,
      if (elementToken != null && elementToken.isNotEmpty)
        'element_token': elementToken,
      if (x != null) 'x': x,
      if (y != null) 'y': y,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Types text into the targeted `element_token` or active window in the background.
  Future<CuaToolResult> typeText({
    required String text,
    String? elementToken,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('type_text', {
      'text': text,
      if (elementToken != null && elementToken.isNotEmpty)
        'element_token': elementToken,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Mutates an element's value directly through OS accessibility hooks (`element_token`).
  Future<CuaToolResult> setValue({
    required String elementToken,
    required dynamic value,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('set_value', {
      'element_token': elementToken,
      'value': value,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Sends a single key press (e.g. `Return`, `Tab`, `Escape`).
  Future<CuaToolResult> pressKey({
    required String key,
    String? modifier,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('press_key', {
      'key': key,
      if (modifier != null && modifier.isNotEmpty) 'modifier': modifier,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Sends a modifier key combination (e.g. `ctrl+c`, `alt+tab`, `ctrl+shift+p`).
  Future<CuaToolResult> hotkey({
    required String keys,
    int? pid,
    dynamic windowId,
  }) {
    return callTool('hotkey', {
      'keys': keys,
      if (pid != null) 'pid': pid,
      if (windowId != null) 'window_id': windowId,
    });
  }

  /// Force-terminates a running application process by `pid`.
  Future<CuaToolResult> killApp({required int pid}) {
    return callTool('kill_app', {'pid': pid});
  }

  /// Shuts down the `cua-driver mcp` sidecar process cleanly.
  Future<void> dispose() async {
    _isConnected = false;
    final t = _transport;
    _transport = null;
    if (t != null) {
      await t.close();
    }
  }
}
