import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'sync_channel.dart';
import 'sync_protocol.dart';

/// A daemon-side (host) sync layer — the serving end of a Phone Link style
/// sync layer. Handles inbound `sync.<id>.<op>` messages from companion
/// sessions and pushes events back through [SyncSocketChannel].
abstract class HostSyncLayer {
  /// Layer id matching [kSyncLayerIds].
  String get id;

  /// Host-side enable preference checked during `sync.hello` negotiation.
  /// Defaults to `true`; override to make a layer opt-in.
  Future<bool> get enabled async => true;

  /// Handles one inbound op for this layer. [msg] is the full decoded
  /// message; when it carries an `id`, the layer MUST reply via
  /// [SyncSocketChannel.reply] or [SyncSocketChannel.sendEvent] with a
  /// `result` op — the host auto-replies with an error if it doesn't.
  Future<void> handle(
    SyncSocketChannel channel,
    String op,
    Map<String, dynamic> msg,
  );

  /// Called when a session activates this layer (post-negotiation).
  Future<void> onActivated(SyncSocketChannel channel) async {}

  /// Called when a session deactivates this layer or disconnects.
  Future<void> onDeactivated(SyncSocketChannel channel) async {}

  /// Called by [SyncLayerHost.register] so the layer can broadcast deltas
  /// to peer sessions. Default no-op.
  void bindHost(SyncLayerHost host) {}

  void dispose() {}
}

/// Per-socket channel handed to [HostSyncLayer] implementations.
class SyncSocketChannel implements SyncChannel {
  final WebSocket socket;
  final Map<String, Completer<Map<String, dynamic>>> _pending = {};
  final Set<String> _respondedIds = {};

  /// Resume cursors advertised by the client in `sync.hello`
  /// (`layer id → last applied seq`). Populated during negotiation.
  final Map<String, int> cursors = {};
  int _nextId = 0;
  bool _closed = false;

  SyncSocketChannel(this.socket);

  /// The client's persisted cursor for [layerId], or `null` when the client
  /// has no cursor (first sync / cleared state → full snapshot expected).
  int? cursorFor(String layerId) => cursors[layerId];

  /// Sends `sync.<layer>.<op>` to this socket only.
  @override
  void sendEvent(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
  ]) {
    if (_closed) return;
    _send({'type': syncMessageType(layer, op), ...data});
  }

  /// Request/response toward this socket (rarely used host→client; clients
  /// are normally the requesters). Resolves on `sync.<layer>.result`.
  @override
  Future<Map<String, dynamic>> request(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
    Duration? timeout,
  ]) {
    if (_closed) {
      throw SyncRequestException(layer, op, 'Session is closed');
    }
    final id = 'hreq_${DateTime.now().microsecondsSinceEpoch}_${_nextId++}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _send({'type': syncMessageType(layer, op), 'id': id, ...data});
    return completer.future.timeout(
      timeout ?? const Duration(seconds: 60),
      onTimeout: () {
        _pending.remove(id);
        throw SyncRequestException(layer, op, 'Request timed out');
      },
    );
  }

  /// Replies to an inbound request message. [msg] must be the original
  /// inbound message (its `id` and layer op are reused).
  void reply(
    String layer,
    Map<String, dynamic> msg, {
    bool ok = true,
    Map<String, dynamic>? data,
    String? error,
  }) {
    final id = msg['id']?.toString();
    if (id != null) _respondedIds.add(id);
    _send({
      'type': syncMessageType(layer, 'result'),
      if (id != null) 'id': id,
      'ok': ok,
      if (ok) 'data': data ?? <String, dynamic>{} else 'error': error ?? 'error',
    });
  }

  /// Whether [msg]'s request id was already answered.
  bool wasReplied(Map<String, dynamic> msg) {
    final id = msg['id']?.toString();
    return id == null || _respondedIds.contains(id);
  }

  void _send(Map<String, dynamic> payload) {
    if (_closed) return;
    try {
      socket.add(jsonEncode(payload));
    } catch (_) {
      _closed = true;
    }
  }

  /// Handles an inbound `sync.<layer>.result` reply to a host-initiated
  /// request. Returns true when consumed.
  bool handleResult(Map<String, dynamic> msg) {
    final parsed = parseSyncMessageType(msg['type']?.toString() ?? '');
    if (parsed == null || parsed.op != 'result') return false;
    final id = msg['id']?.toString();
    if (id == null) return false;
    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return true;
    if (msg['ok'] == false) {
      completer.completeError(SyncRequestException(
        parsed.layer,
        'request',
        msg['error']?.toString() ?? 'Request failed',
      ));
    } else {
      final data = msg['data'];
      completer.complete(
        data is Map<String, dynamic> ? data : <String, dynamic>{},
      );
    }
    return true;
  }

  void close() {
    _closed = true;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(
          const SyncRequestException('', '', 'Session closed'),
        );
      }
    }
    _pending.clear();
  }
}

/// Registry of host-side sync layers plus per-socket capability negotiation
/// and event broadcast — the daemon's equivalent of Phone Link's layer
/// manager.
///
/// Wire into `LocalBridgeDaemon`:
/// ```dart
/// final host = SyncLayerHost()
///   ..register(MemorySyncHostLayer(database))
///   ..register(NotificationSyncHostLayer(database, ...));
/// // in _handleSessionMessage default branch:
/// if (await host.handleMessage(socket, msg)) break;
/// // in socket cleanup:
/// host.removeSocket(socket);
/// ```
class SyncLayerHost {
  final Map<String, HostSyncLayer> _layers = {};
  final Map<WebSocket, Set<String>> _enabled = {};
  final Map<WebSocket, SyncSocketChannel> _channels = {};

  /// Optional sink for host-originated layer events (e.g. the daemon
  /// forwards them to its SSE `/api/events` stream).
  final void Function(String layer, String op, Map<String, dynamic> data)?
      onEvent;

  SyncLayerHost({this.onEvent});

  /// Registered layer ids, sorted for deterministic `sync.hello_ack`.
  List<String> get layerIds => _layers.keys.toList()..sort();

  void register(HostSyncLayer layer) {
    _layers[layer.id] = layer;
    layer.bindHost(this);
  }

  HostSyncLayer? layer(String id) => _layers[id];

  /// Layers currently enabled by at least one connected session.
  Set<String> get activeLayerIds {
    final ids = <String>{};
    for (final set in _enabled.values) {
      ids.addAll(set);
    }
    return ids;
  }

  /// Whether any connected session has [layerId] enabled.
  bool isLayerActive(String layerId) => activeLayerIds.contains(layerId);

  /// Routes an inbound session message. Returns `true` when the message was
  /// a sync-protocol message (consumed), `false` for unrelated types.
  Future<bool> handleMessage(WebSocket socket, Map<String, dynamic> msg) async {
    final type = msg['type']?.toString() ?? '';
    if (type == 'sync.hello') {
      await _handleHello(socket, msg);
      return true;
    }
    final parsed = parseSyncMessageType(type);
    if (parsed == null || parsed.op == 'result') {
      // Result replies to host-initiated requests.
      final channel = _channels[socket];
      if (channel != null && channel.handleResult(msg)) return true;
      return false;
    }
    final enabled = _enabled[socket];
    final layer = _layers[parsed.layer];
    if (enabled == null || !enabled.contains(parsed.layer) || layer == null) {
      _replyError(socket, parsed.layer, msg, 'Sync layer not enabled');
      return true;
    }
    final channel = _channels.putIfAbsent(
      socket,
      () => SyncSocketChannel(socket),
    );
    try {
      await layer.handle(channel, parsed.op, msg);
    } catch (e) {
      _replyError(socket, parsed.layer, msg, e.toString());
    }
    // Safety net: request messages must always be answered.
    final id = msg['id']?.toString();
    if (id != null && !channel.wasReplied(msg)) {
      _replyError(socket, parsed.layer, msg, 'Layer did not respond');
    }
    return true;
  }

  void _replyError(
    WebSocket socket,
    String layer,
    Map<String, dynamic> msg,
    String error,
  ) {
    final id = msg['id']?.toString();
    try {
      socket.add(jsonEncode({
        'type': syncMessageType(layer, 'result'),
        if (id != null) 'id': id,
        'ok': false,
        'error': error,
      }));
    } catch (_) {}
  }

  Future<void> _handleHello(
    WebSocket socket,
    Map<String, dynamic> msg,
  ) async {
    final requested = msg['layers'];
    final wanted = <String>{
      if (requested is List)
        for (final id in requested) id?.toString() ?? '',
    }..removeWhere((s) => s.isEmpty);

    // Intersect client request with registered AND locally-enabled layers.
    final candidates = <String>[];
    for (final id in _layers.keys) {
      if (!wanted.contains(id)) continue;
      try {
        if (await _layers[id]!.enabled) candidates.add(id);
      } catch (_) {}
    }
    candidates.sort();
    final granted = candidates;

    _enabled[socket] = granted.toSet();
    final channel = _channels.putIfAbsent(
      socket,
      () => SyncSocketChannel(socket),
    );
    // Adopt the client's per-layer resume cursors before activation so
    // layers can replay journal deltas instead of pushing full snapshots.
    channel.cursors.clear();
    final rawCursors = msg['cursors'];
    if (rawCursors is Map) {
      for (final entry in rawCursors.entries) {
        final layerId = entry.key?.toString();
        final raw = entry.value;
        final seq = raw is int
            ? raw
            : raw is num
                ? raw.toInt()
                : int.tryParse('$raw');
        if (layerId != null && layerId.isNotEmpty && seq != null) {
          channel.cursors[layerId] = seq;
        }
      }
    }
    channel._send({
      'type': 'sync.hello_ack',
      if (msg['id'] != null) 'id': msg['id'],
      'layers': granted,
      'server': 'device-assistant',
    });

    for (final id in granted) {
      try {
        await _layers[id]!.onActivated(channel);
      } catch (_) {}
    }
    onEvent?.call('hello', 'ack', {'layers': granted});
  }

  /// Broadcasts `sync.<layer>.<op>` to every session that enabled [layer].
  /// [exclude] skips one socket (typically the originator of a change).
  void broadcast(
    String layer,
    String op,
    Map<String, dynamic> data, {
    WebSocket? exclude,
  }) {
    final payload = jsonEncode({
      'type': syncMessageType(layer, op),
      ...data,
    });
    for (final entry in List.of(_enabled.entries)) {
      final socket = entry.key;
      if (socket == exclude || !entry.value.contains(layer)) continue;
      try {
        socket.add(payload);
      } catch (_) {
        _enabled.remove(socket);
        _channels.remove(socket)?.close();
      }
    }
    onEvent?.call(layer, op, data);
  }

  /// Tears down per-socket sync state on disconnect.
  void removeSocket(WebSocket socket) {
    final was = _enabled.remove(socket);
    final channel = _channels.remove(socket);
    channel?.close();
    if (was == null) return;
    for (final id in was) {
      final layer = _layers[id];
      if (layer == null) continue;
      // Only notify deactivation when no other session still uses the layer.
      if (!isLayerActive(id)) {
        try {
          unawaited(
            layer.onDeactivated(channel ?? SyncSocketChannel(socket)),
          );
        } catch (_) {}
      }
    }
  }

  /// Closes all per-socket state without disposing registered layers —
  /// used when the daemon stops but may be restarted on the same instance.
  void reset() {
    for (final socket in _enabled.keys.toList()) {
      removeSocket(socket);
    }
    for (final channel in _channels.values) {
      channel.close();
    }
    _channels.clear();
    _enabled.clear();
  }

  Future<void> dispose() async {
    for (final channel in _channels.values) {
      channel.close();
    }
    _channels.clear();
    _enabled.clear();
    for (final layer in _layers.values) {
      layer.dispose();
    }
    _layers.clear();
  }
}
