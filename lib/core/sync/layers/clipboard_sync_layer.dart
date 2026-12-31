import 'dart:async';
import 'dart:convert';

import '../../security/key_vault.dart';
import '../sync_channel.dart';
import '../sync_layer_host.dart';
import '../sync_session.dart';

/// Poll-based clipboard sync engine shared by host and client layers.
///
/// Clipboard change notification isn't exposed uniformly across platforms,
/// so the engine polls [readClipboard] on an interval. Changes are hashed to
/// suppress echo: text written via [applyRemote] is recorded so the next
/// poll doesn't re-emit it as a local change.
class ClipboardSyncEngine {
  final Future<String?> Function() readClipboard;
  final Future<void> Function(String text) writeClipboard;
  final Duration pollInterval;

  /// Called when the *local* clipboard changes (peer should be notified).
  void Function(String text)? onLocalChange;

  Timer? _timer;
  String? _lastLocalHash;
  String? _lastRemoteHash;
  bool _pollInFlight = false;
  bool _disposed = false;

  ClipboardSyncEngine({
    required this.readClipboard,
    required this.writeClipboard,
    this.pollInterval = const Duration(seconds: 2),
  });

  static String _hash(String? text) => text == null ? '' : _fnv1a(text);

  /// FNV-1a 32-bit — sufficient for change detection (not security).
  static String _fnv1a(String text) {
    var hash = 0x811c9dc5;
    for (final unit in utf8.encode(text)) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16);
  }

  /// Starts polling. Safe to call once; subsequent calls are no-ops.
  void start() {
    if (_timer != null || _disposed) return;
    _timer = Timer.periodic(pollInterval, (_) => unawaited(_poll()));
    unawaited(_poll());
  }

  Future<void> _poll() async {
    if (_pollInFlight || _disposed) return;
    _pollInFlight = true;
    try {
      final text = await readClipboard();
      if (_disposed) return;
      final hash = _hash(text);
      if (hash == _lastLocalHash || hash == _lastRemoteHash) return;
      _lastLocalHash = hash;
      final callback = onLocalChange;
      if (callback != null && text != null && text.isNotEmpty) {
        callback(text);
      }
    } catch (_) {
      // Clipboard read failures (permissions, no display) are non-fatal.
    } finally {
      _pollInFlight = false;
    }
  }

  /// Applies text received from the peer and suppresses the resulting local
  /// change notification.
  Future<void> applyRemote(String text) async {
    _lastRemoteHash = _hash(text);
    _lastLocalHash = _hash(text);
    try {
      await writeClipboard(text);
    } catch (_) {}
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void dispose() {
    _disposed = true;
    stop();
  }
}

/// Host side: one shared engine per daemon. Local clipboard changes are
/// broadcast to every session that enabled the layer (excluding the socket
/// that originated an inbound `set`); inbound `set` ops write the local
/// clipboard with echo suppression.
class ClipboardSyncHostLayer extends HostSyncLayer {
  final Future<String?> Function()? readClipboard;
  final Future<void> Function(String text)? writeClipboard;
  final Duration pollInterval;
  final KeyVault? keyVault;

  ClipboardSyncEngine? _engine;
  int _activeSessions = 0;

  ClipboardSyncHostLayer({
    this.readClipboard,
    this.writeClipboard,
    this.keyVault,
    this.pollInterval = const Duration(seconds: 2),
  });

  @override
  String get id => 'clipboard';

  @override
  Future<bool> get enabled async =>
      await keyVault?.getSyncLayerEnabled(id) ?? true;

  @override
  Future<void> onActivated(SyncSocketChannel channel) async {
    _activeSessions++;
    _ensureEngine()?.start();
    // Resume: push the current host clipboard so the client converges even
    // if it missed changes while disconnected (echo suppression on both
    // engines prevents a re-broadcast loop).
    final read = readClipboard;
    if (read != null) {
      try {
        final text = await read();
        if (text != null && text.isNotEmpty) {
          channel.sendEvent('clipboard', 'set', {'text': text});
        }
      } catch (_) {}
    }
  }

  @override
  Future<void> onDeactivated(SyncSocketChannel channel) async {
    _activeSessions = (_activeSessions - 1).clamp(0, 1 << 30);
    if (_activeSessions <= 0) {
      _engine?.stop();
    }
  }

  ClipboardSyncEngine? _ensureEngine() {
    final read = readClipboard;
    final write = writeClipboard;
    if (read == null || write == null) return null;
    final engine = _engine ??= ClipboardSyncEngine(
      readClipboard: read,
      writeClipboard: write,
      pollInterval: pollInterval,
    );
    engine.onLocalChange = (text) {
      _host?.broadcast('clipboard', 'set', {'text': text});
    };
    return engine;
  }

  @override
  Future<void> handle(
    SyncSocketChannel channel,
    String op,
    Map<String, dynamic> msg,
  ) async {
    if (op == 'set') {
      final text = msg['text']?.toString();
      if (text == null || text.isEmpty) {
        channel.reply('clipboard', msg, ok: false, error: 'text is required');
        return;
      }
      await _ensureEngine()?.applyRemote(text);
      channel.reply('clipboard', msg, data: {'status': 'done'});
      return;
    }
    channel.reply(
      'clipboard',
      msg,
      ok: false,
      error: 'Unknown clipboard op: $op',
    );
  }

  SyncLayerHost? _host;

  @override
  void bindHost(SyncLayerHost host) => _host = host;

  @override
  void dispose() {
    _engine?.dispose();
    _engine = null;
  }
}

/// Client side: polls the local clipboard and pushes changes to the host;
/// inbound `set` events write the local clipboard.
class ClipboardSyncClientLayer extends SyncLayer {
  final KeyVault? keyVault;
  final Future<String?> Function()? readClipboard;
  final Future<void> Function(String text)? writeClipboard;
  final Duration pollInterval;

  ClipboardSyncEngine? _engine;
  SyncChannel? _channel;

  ClipboardSyncClientLayer({
    this.keyVault,
    this.readClipboard,
    this.writeClipboard,
    this.pollInterval = const Duration(seconds: 2),
  });

  @override
  String get id => 'clipboard';

  @override
  String get displayName => 'Clipboard';

  @override
  Future<bool> get enabled async {
    final vault = keyVault;
    if (vault == null) return true;
    return await vault.getSyncLayerEnabled(id) ?? true;
  }

  @override
  Future<void> onActivated(SyncChannel channel) async {
    _channel = channel;
    final read = readClipboard;
    final write = writeClipboard;
    if (read == null || write == null) return;
    _engine =
        ClipboardSyncEngine(
            readClipboard: read,
            writeClipboard: write,
            pollInterval: pollInterval,
          )
          ..onLocalChange = (text) {
            channel.sendEvent('clipboard', 'set', {'text': text});
          };
    _engine!.start();
  }

  @override
  Future<void> onDeactivated(SyncChannel channel) async {
    _engine?.dispose();
    _engine = null;
    _channel = null;
  }

  @override
  Future<void> handleEvent(
    SyncChannel channel,
    String event,
    Map<String, dynamic> msg,
  ) async {
    if (event == 'set') {
      final text = msg['text']?.toString();
      if (text != null && text.isNotEmpty) {
        await _engine?.applyRemote(text);
      }
    }
  }

  /// Pushes text to the peer's clipboard.
  Future<bool> pushText(String text) async {
    final channel = _channel;
    if (channel == null || text.isEmpty) return false;
    try {
      await channel.request('clipboard', 'set', {'text': text});
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _engine?.dispose();
    _engine = null;
  }
}
