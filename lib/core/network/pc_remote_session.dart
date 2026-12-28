import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'tls_pinning.dart';

/// A decoded desktop screen frame streamed over the remote session socket.
class PcScreenFrame {
  final Uint8List bytes;
  final int timestampMs;

  const PcScreenFrame({required this.bytes, required this.timestampMs});
}

/// Persistent WebSocket session to a desktop [LocalBridgeDaemon] `/ws/session`
/// endpoint — the "Link to Windows" style remote-control channel.
///
/// Supports:
/// - Live screen frame subscription (`subscribeScreen` / `screenFrames`)
/// - Remote input injection (`sendInput`)
/// - Arbitrary tool commands routed through the daemon's approval gate
///   (`sendCommand`)
class PcRemoteSession {
  final WebSocketChannel _channel;
  final StreamController<Map<String, dynamic>> _messages =
      StreamController<Map<String, dynamic>>.broadcast();
  final Map<String, Completer<Map<String, dynamic>>> _pendingCommands = {};
  int _nextCommandId = 1;
  bool _disposed = false;

  PcRemoteSession._(this._channel) {
    _channel.stream.listen(
      _onMessage,
      onError: (_) {},
      onDone: () {
        _disposed = true;
        for (final completer in _pendingCommands.values) {
          if (!completer.isCompleted) {
            completer.completeError(StateError('Session disconnected'));
          }
        }
        _pendingCommands.clear();
        unawaited(_messages.close());
      },
      cancelOnError: false,
    );
  }

  /// Connects to `serverUrl`'s `/ws/session` endpoint (http→ws, https→wss).
  /// When [authToken] is provided it is sent as the `?token=` query parameter
  /// (the daemon also accepts the `X-Zen-Auth-Token` handshake header).
  ///
  /// [certFingerprint] is the daemon's advertised `tls_fingerprint` (SHA-256
  /// of the certificate DER); required for `wss://` endpoints serving a
  /// self-signed certificate.
  static Future<PcRemoteSession> connect(
    String serverUrl, {
    Map<String, String>? headers,
    String? authToken,
    String? certFingerprint,
  }) async {
    final base = Uri.parse(serverUrl.replaceAll(RegExp(r'/+$'), ''));
    final wsScheme = base.scheme == 'https' ? 'wss' : 'ws';
    final mergedHeaders = <String, String>{
      ...?headers,
      if (authToken != null && authToken.isNotEmpty)
        'X-Zen-Auth-Token': authToken,
    };
    final uri = base.replace(
      scheme: wsScheme,
      path: '/ws/session',
      query: authToken != null && authToken.isNotEmpty
          ? 'token=${Uri.encodeQueryComponent(authToken)}'
          : null,
    );
    final channel = connectWebSocketPinned(
      uri,
      protocols: const [],
      headers: mergedHeaders.isEmpty ? null : mergedHeaders,
      certFingerprint: certFingerprint,
    );
    await channel.ready;
    return PcRemoteSession._(channel);
  }

  /// All decoded JSON messages from the daemon.
  Stream<Map<String, dynamic>> get messages => _messages.stream;

  /// Decoded screen frames (only populated while subscribed).
  Stream<PcScreenFrame> get screenFrames => _messages.stream
      .where((m) => m['type'] == 'screen_frame')
      .map((m) {
        final data = m['data'];
        if (data is! String) {
          return const PcScreenFrame(bytes: Uint8List(0), timestampMs: 0);
        }
        try {
          return PcScreenFrame(
            bytes: base64Decode(data),
            timestampMs: (m['ts'] as num?)?.toInt() ?? 0,
          );
        } catch (_) {
          return const PcScreenFrame(bytes: Uint8List(0), timestampMs: 0);
        }
      })
      .where((f) => f.bytes.isNotEmpty);

  void _onMessage(dynamic raw) {
    try {
      final text = raw is String ? raw : utf8.decode(raw as List<int>);
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) return;

      final type = decoded['type']?.toString();
      if (type == 'command_result') {
        final id = decoded['id']?.toString();
        if (id != null && _pendingCommands.containsKey(id)) {
          final completer = _pendingCommands.remove(id)!;
          if (!completer.isCompleted) {
            final result = decoded['result'];
            completer.complete(
              result is Map<String, dynamic>
                  ? result
                  : <String, dynamic>{'result': result},
            );
          }
          return;
        }
      }
      if (!_messages.isClosed) {
        _messages.add(decoded);
      }
    } catch (_) {}
  }

  void _send(Map<String, dynamic> message) {
    if (_disposed) return;
    try {
      _channel.sink.add(jsonEncode(message));
    } catch (_) {}
  }

  /// Starts receiving live desktop frames at [fps] (1–15).
  void subscribeScreen({int fps = 2}) {
    _send({'type': 'subscribe_screen', 'fps': fps});
  }

  void unsubscribeScreen() {
    _send({'type': 'unsubscribe_screen'});
  }

  /// Injects a remote input action (`click`, `double_click`, `move`, `type`,
  /// `scroll`, `key`, `hotkey`, `drag`). Resolves with the daemon's
  /// `input_result` payload when [id] is provided, otherwise fire-and-forget.
  void sendInput(
    String action, {
    Map<String, dynamic> args = const {},
    String? id,
  }) {
    _send({
      'type': 'input',
      'action': action,
      'args': args,
      if (id != null) 'id': id,
    });
  }

  /// Executes a tool on the remote host through the daemon's approval gate.
  /// Resolves with the tool result map from `command_result`.
  Future<Map<String, dynamic>> sendCommand(
    String tool, {
    Map<String, dynamic> args = const {},
    Duration timeout = const Duration(seconds: 60),
  }) {
    final id = 'cmd_${_nextCommandId++}';
    final completer = Completer<Map<String, dynamic>>();
    _pendingCommands[id] = completer;
    _send({'type': 'command', 'id': id, 'tool': tool, 'args': args});
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pendingCommands.remove(id);
        return {'status': 'error', 'error': 'Command timed out'};
      },
    );
  }

  /// Sends an arbitrary JSON message (used by the sync-layer protocol).
  void sendRaw(Map<String, dynamic> message) => _send(message);

  /// Convenience: capture a single screenshot frame via `capture_screen`.
  Future<Map<String, dynamic>> captureScreen() =>
      sendCommand('capture_screen', args: const {});

  Future<void> ping() async {
    _send({'type': 'ping'});
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    unsubscribeScreen();
    await _channel.sink.close();
    if (!_messages.isClosed) {
      await _messages.close();
    }
  }
}
