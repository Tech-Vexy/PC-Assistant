import 'dart:async';

import '../network/pc_remote_session.dart';
import 'sync_channel.dart';
import 'sync_protocol.dart';

/// A companion-side sync layer (Phone Link style): an independent module
/// that negotiates itself over the shared session channel, keeps its own
/// sync state, and surfaces its own events.
///
/// Implementations live in `lib/core/sync/layers/`. The layer only becomes
/// active when both sides advertise its id during `sync.hello` negotiation
/// and the local [enabled] preference allows it.
abstract class SyncLayer {
  /// Layer id matching [kSyncLayerIds] (e.g. `memory`).
  String get id;

  /// Human-facing name for diagnostics/UI.
  String get displayName;

  /// Local enable preference (usually backed by [KeyVault]).
  Future<bool> get enabled;

  /// Persisted resume cursor advertised in `sync.hello` (`null` = the peer
  /// should send a full state snapshot). Interpretation is layer-specific:
  /// the memory layer uses the host's `sync_journal` seq; the notifications
  /// layer uses the host archive row id.
  Future<int?> get syncCursor async => null;

  /// Records a new cursor after the layer applies host state/deltas.
  Future<void> setSyncCursor(int seq) async {}

  /// Called once the peer acknowledges this layer as mutually active.
  Future<void> onActivated(SyncChannel channel) async {}

  /// Called when the session drops or the peer disables the layer.
  Future<void> onDeactivated(SyncChannel channel) async {}

  /// Inbound event/push for this layer (ops other than `result`).
  /// [event] is the op segment of `sync.<id>.<event>`.
  Future<void> handleEvent(
    SyncChannel channel,
    String event,
    Map<String, dynamic> msg,
  ) async {}

  /// Releases resources (timers, stream subscriptions).
  void dispose() {}
}

/// Client-side sync session: wraps a [PcRemoteSession], performs the
/// `sync.hello` capability negotiation, and routes `sync.*` messages to the
/// registered [SyncLayer]s.
///
/// Typical companion flow:
/// ```dart
/// final session = await SyncSession.connect(
///   pcUrl,
///   authToken: token,
///   certFingerprint: fp,
///   layers: [MemorySyncClientLayer(...), ClipboardSyncClientLayer(...)],
/// );
/// await session.start();
/// ```
class SyncSession {
  final PcRemoteSession _session;
  final List<SyncLayer> _layers;
  final String clientName;
  final ClientSyncChannel _channel;
  final Map<String, SyncLayer> _byId = {};
  final Set<String> _activeLayers = {};
  final Map<String, Completer<Map<String, dynamic>>> _helloPending = {};
  StreamSubscription<Map<String, dynamic>>? _sub;
  bool _started = false;
  bool _disposed = false;

  SyncSession._({
    required PcRemoteSession session,
    required List<SyncLayer> layers,
    required this.clientName,
  })  : _session = session,
        _layers = layers,
        _channel = ClientSyncChannel(session) {
    for (final layer in _layers) {
      _byId[layer.id] = layer;
    }
  }

  /// Connects to a daemon `/ws/session` endpoint and builds the session.
  /// Does not negotiate until [start] is called.
  static Future<SyncSession> connect(
    String serverUrl, {
    Map<String, String>? headers,
    String? authToken,
    String? certFingerprint,
    List<SyncLayer> layers = const [],
    String clientName = 'companion',
    Duration connectTimeout = const Duration(seconds: 10),
  }) async {
    final session = await PcRemoteSession.connect(
      serverUrl,
      headers: headers,
      authToken: authToken,
      certFingerprint: certFingerprint,
    ).timeout(connectTimeout);
    return SyncSession._(
      session: session,
      layers: layers,
      clientName: clientName,
    );
  }

  /// Layer ids the peer acknowledged during negotiation.
  Set<String> get activeLayers => Set.unmodifiable(_activeLayers);

  /// Whether [layerId] is mutually active on this session.
  bool isActive(String layerId) => _activeLayers.contains(layerId);

  /// Sends the `sync.hello` handshake and activates acknowledged layers.
  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;

    // Only advertise layers whose local preference allows them, and attach
    // each layer's persisted resume cursor so the host can replay deltas
    // instead of pushing a full snapshot.
    final enabledIds = <String>[];
    final cursors = <String, int>{};
    for (final layer in _layers) {
      try {
        if (await layer.enabled) {
          enabledIds.add(layer.id);
          final cursor = await layer.syncCursor;
          if (cursor != null) cursors[layer.id] = cursor;
        }
      } catch (_) {}
    }

    _sub = _session.messages.listen(_onMessage);

    Map<String, dynamic>? ack;
    try {
      ack = await _requestRaw('sync.hello', {
        'client': clientName,
        'layers': enabledIds,
        'cursors': cursors,
      }).timeout(const Duration(seconds: 8));
    } catch (_) {
      ack = null;
    }

    final acked = ack?['layers'];
    if (acked is List) {
      for (final id in acked) {
        final sid = id?.toString();
        if (sid != null && _byId.containsKey(sid)) {
          _activeLayers.add(sid);
        }
      }
    } else {
      // Peer predates sync support — nothing to activate.
      _activeLayers.clear();
    }

    for (final id in _activeLayers) {
      try {
        await _byId[id]!.onActivated(_channel);
      } catch (_) {}
    }
  }

  /// Raw request used for the handshake itself (bypasses layer routing).
  Future<Map<String, dynamic>> _requestRaw(
    String type,
    Map<String, dynamic> payload,
  ) {
    final id = 'hello_${DateTime.now().microsecondsSinceEpoch}';
    final completer = Completer<Map<String, dynamic>>();
    _helloPending[id] = completer;
    _session.sendRaw({'type': type, 'id': id, ...payload});
    return completer.future;
  }

  /// Request/response against an active layer.
  Future<Map<String, dynamic>> call(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
    Duration? timeout,
  ]) =>
      _channel.request(layer, op, data, timeout);

  void _onMessage(Map<String, dynamic> msg) {
    final type = msg['type']?.toString() ?? '';

    // Hello handshake reply.
    if (type == 'sync.hello_ack' || type == 'sync.hello.result') {
      final id = msg['id']?.toString();
      final completer = id == null ? null : _helloPending.remove(id);
      if (completer != null && !completer.isCompleted) {
        completer.complete(msg);
      }
      return;
    }

    // Request replies.
    if (_channel.handleResult(msg)) return;

    // Layer events.
    final parsed = parseSyncMessageType(type);
    if (parsed == null) return;
    if (parsed.op == 'result') return;
    final layer = _byId[parsed.layer];
    if (layer == null || !_activeLayers.contains(parsed.layer)) return;
    unawaited(layer.handleEvent(_channel, parsed.op, msg));
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _sub?.cancel();
    for (final completer in _helloPending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('Sync session closed'));
      }
    }
    _helloPending.clear();
    _channel.close();
    for (final layer in _layers) {
      try {
        await layer.onDeactivated(_channel);
      } catch (_) {}
      layer.dispose();
    }
    _activeLayers.clear();
    await _session.dispose();
  }
}
