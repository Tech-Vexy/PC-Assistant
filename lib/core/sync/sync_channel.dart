import 'dart:async';

import '../network/pc_remote_session.dart';
import 'sync_protocol.dart';

/// Transport-agnostic channel used by [SyncLayer] implementations to talk to
/// the peer. Implemented by [ClientSyncChannel] on companion devices and by
/// `SyncSocketChannel` inside `SyncLayerHost` on the daemon.
abstract class SyncChannel {
  /// Fire-and-forget event for [layer]. Peer routes it to the matching
  /// layer's `handleEvent`/`handle` as op [op].
  void sendEvent(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
  ]);

  /// Request/response call. Sends `sync.<layer>.<op>` with a unique `id` and
  /// resolves with the peer's `data` payload (or throws [SyncRequestException]
  /// on `ok:false`/timeout/transport failure).
  Future<Map<String, dynamic>> request(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
    Duration? timeout,
  ]);
}

/// Error surfaced when a sync request fails or the peer reports `ok:false`.
class SyncRequestException implements Exception {
  final String layer;
  final String op;
  final String message;

  const SyncRequestException(this.layer, this.op, this.message);

  @override
  String toString() => 'SyncRequestException($layer.$op): $message';
}

/// Client-side channel over a [PcRemoteSession].
class ClientSyncChannel implements SyncChannel {
  final PcRemoteSession _session;
  final Map<String, Completer<Map<String, dynamic>>> _pending = {};
  int _nextId = 0;
  bool _closed = false;

  ClientSyncChannel(this._session);

  @override
  void sendEvent(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
  ]) {
    if (_closed) return;
    _session.sendRaw({
      'type': syncMessageType(layer, op),
      ...data,
    });
  }

  @override
  Future<Map<String, dynamic>> request(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
    Duration? timeout,
  ]) {
    if (_closed) {
      throw SyncRequestException(layer, op, 'Sync session is closed');
    }
    final id = 'sreq_${DateTime.now().microsecondsSinceEpoch}_${_nextId++}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _session.sendRaw({
      'type': syncMessageType(layer, op),
      'id': id,
      ...data,
    });
    return completer.future.timeout(
      timeout ?? const Duration(seconds: 60),
      onTimeout: () {
        _pending.remove(id);
        throw SyncRequestException(layer, op, 'Request timed out');
      },
    );
  }

  /// Handles an inbound `sync.<layer>.result` message. Returns `true` when
  /// the message was a result for a pending request.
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
          const SyncRequestException('', '', 'Sync session closed'),
        );
      }
    }
    _pending.clear();
  }
}
