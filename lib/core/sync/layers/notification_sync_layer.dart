import 'dart:async';

import '../../database/local_database.dart';
import '../../security/key_vault.dart';
import '../sync_channel.dart';
import '../sync_layer_host.dart';
import '../sync_session.dart';

int? _asInt(dynamic v) => v is int
    ? v
    : v is num
    ? v.toInt()
    : int.tryParse('$v');

/// Optional scrubber applied to inbound remote notifications before they are
/// archived/broadcast (wired to `SensitiveAppGuard.scrubNotification`).
typedef NotificationScrubber = Map<String, dynamic>? Function({
  required String packageName,
  required String title,
  required String text,
});

Map<String, dynamic> _notificationJson(Map<String, dynamic> row) {
  return {
    'id': row['id'],
    'key': row['key'],
    'package': row['package_name'],
    'app': row['app_name'],
    'title': row['title'],
    'content': row['content'],
    'timestamp': row['timestamp'],
    'is_read': row['is_read'] == 1 || row['is_read'] == true,
    'category': row['category'],
  };
}

/// Host side: archives remote-posted notifications into
/// `notifications_archive`, serves history via `list`, and broadcasts
/// `sync.notification.posted`/`read` events to enabled sessions.
class NotificationSyncHostLayer extends HostSyncLayer {
  final LocalDatabase database;
  final NotificationScrubber? scrubber;
  final KeyVault? keyVault;

  /// Invoked for every accepted remote notification (e.g. daemon forwards
  /// to its SSE stream or a desktop notifier).
  final void Function(Map<String, dynamic> notification)? onNotification;

  NotificationSyncHostLayer(
    this.database, {
    this.scrubber,
    this.keyVault,
    this.onNotification,
  });

  @override
  String get id => 'notifications';

  @override
  Future<bool> get enabled async =>
      await keyVault?.getSyncLayerEnabled(id) ?? true;

  @override
  Future<void> handle(
    SyncSocketChannel channel,
    String op,
    Map<String, dynamic> msg,
  ) async {
    switch (op) {
      case 'post':
        await _handlePost(channel, msg);
        return;
      case 'list':
        final limit = (msg['limit'] as num?)?.toInt() ?? 50;
        final since = (msg['since_id'] as num?)?.toInt();
        var rows = database.getArchivedNotifications(limit: 200);
        if (since != null) {
          rows = rows
              .where((r) => ((r['id'] as num?)?.toInt() ?? 0) > since)
              .toList();
        }
        rows = rows.take(limit.clamp(1, 200)).toList();
        channel.reply(
          'notifications',
          msg,
          data: {'notifications': rows.map(_notificationJson).toList()},
        );
        return;
      case 'mark_read':
        final key = msg['key']?.toString() ?? '';
        if (key.isEmpty) {
          channel.reply(
            'notifications',
            msg,
            ok: false,
            error: 'key is required',
          );
          return;
        }
        database.markNotificationRead(key);
        _broadcast(channel, 'read', {'key': key});
        channel.reply('notifications', msg, data: {'status': 'done'});
        return;
      case 'clear':
        database.clearArchivedNotifications();
        _broadcast(channel, 'cleared', const {});
        channel.reply('notifications', msg, data: {'status': 'done'});
        return;
      default:
        channel.reply(
          'notifications',
          msg,
          ok: false,
          error: 'Unknown notification op: $op',
        );
    }
  }

  Future<void> _handlePost(
    SyncSocketChannel channel,
    Map<String, dynamic> msg,
  ) async {
    var packageName =
        msg['package']?.toString() ?? msg['package_name']?.toString() ?? '';
    var title = msg['title']?.toString() ?? '';
    var text = msg['text']?.toString() ?? msg['content']?.toString() ?? '';
    if (packageName.isEmpty && title.isEmpty && text.isEmpty) {
      channel.reply(
        'notifications',
        msg,
        ok: false,
        error: 'Empty notification',
      );
      return;
    }

    final scrub = scrubber;
    if (scrub != null) {
      final scrubbed = scrub(
        packageName: packageName,
        title: title,
        text: text,
      );
      if (scrubbed == null) {
        // Shielded/sensitive source — drop silently but confirm receipt.
        channel.reply(
          'notifications',
          msg,
          data: {'status': 'dropped', 'reason': 'privacy_shield'},
        );
        return;
      }
      packageName = scrubbed['packageName']?.toString() ?? packageName;
      title = scrubbed['title']?.toString() ?? title;
      text = scrubbed['text']?.toString() ?? text;
    }

    final ts =
        (msg['timestamp'] as num?)?.toInt() ??
        DateTime.now().millisecondsSinceEpoch;
    final key = msg['key']?.toString().trim().isNotEmpty == true
        ? msg['key'].toString()
        : 'remote_${ts}_$packageName';
    final appName = msg['app']?.toString() ?? msg['app_name']?.toString() ?? '';
    final category = msg['category']?.toString() ?? 'general';

    database.archiveNotification(
      key: key,
      packageName: packageName,
      appName: appName,
      title: title,
      content: text,
      timestamp: ts,
      category: category,
    );

    final row = database
        .getArchivedNotifications(limit: 1)
        .firstWhere(
          (r) => r['key'] == key,
          orElse: () => <String, dynamic>{
            'id': null,
            'key': key,
            'package_name': packageName,
            'app_name': appName,
            'title': title,
            'content': text,
            'timestamp': ts,
            'is_read': 0,
            'category': category,
          },
        );
    final notification = _notificationJson(row);

    _broadcast(channel, 'posted', {'notification': notification});
    onNotification?.call(notification);
    channel.reply('notifications', msg, data: {'status': 'done'});
  }

  void _broadcast(
    SyncSocketChannel origin,
    String op,
    Map<String, dynamic> data,
  ) {
    _host?.broadcast('notifications', op, data, exclude: origin.socket);
  }

  SyncLayerHost? _host;

  @override
  void bindHost(SyncLayerHost host) => _host = host;
}

/// Client side: forwards local notification events to the host and exposes
/// the host's notification history.
///
/// [notificationSource] should emit maps with `packageName`/`package`,
/// `title`, `text`/`content`, and optionally `timestamp` (Android:
/// `AndroidBridge.notificationPostedStream`).
class NotificationSyncClientLayer extends SyncLayer {
  final KeyVault? keyVault;

  /// Optional local archive: inbound `posted` events (live and catch-up
  /// replay) are stored here so the device keeps its own history.
  final LocalDatabase? archive;
  final Stream<Map<String, dynamic>>? notificationSource;
  StreamSubscription<Map<String, dynamic>>? _sub;
  SyncChannel? _channel;
  final Set<String> _seenKeys = {};

  NotificationSyncClientLayer({
    this.keyVault,
    this.archive,
    this.notificationSource,
  });

  @override
  String get id => 'notifications';

  @override
  String get displayName => 'Notifications';

  @override
  Future<bool> get enabled async {
    final vault = keyVault;
    if (vault == null) return true;
    return await vault.getSyncLayerEnabled(id) ?? true;
  }

  /// Cursor = highest host archive row id applied (null → catch up from
  /// the beginning on next activation).
  @override
  Future<int?> get syncCursor async => await keyVault?.getSyncCursor(id);

  @override
  Future<void> setSyncCursor(int seq) async {
    await keyVault?.setSyncCursor(id, seq);
  }

  @override
  Future<void> onActivated(SyncChannel channel) async {
    _channel = channel;
    final source = notificationSource;
    if (source != null) {
      _sub = source.listen((raw) {
        final packageName =
            raw['packageName']?.toString() ?? raw['package']?.toString() ?? '';
        final title = raw['title']?.toString() ?? '';
        final text =
            raw['text']?.toString() ?? raw['content']?.toString() ?? '';
        if (packageName.isEmpty && title.isEmpty && text.isEmpty) return;
        final ts =
            (raw['timestamp'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch;
        final key = 'local_${ts}_$packageName';
        if (!_seenKeys.add(key)) return;
        if (_seenKeys.length > 500) {
          _seenKeys.remove(_seenKeys.first);
        }
        channel.sendEvent('notifications', 'post', {
          'key': key,
          'package': packageName,
          'title': title,
          'text': text,
          'timestamp': ts,
        });
      });
    }
    await _catchUp(channel);
  }

  /// Replays host-archived notifications newer than the persisted cursor so
  /// posts made while this device was offline are not lost.
  Future<void> _catchUp(SyncChannel channel) async {
    final cursor = await syncCursor;
    if (cursor == null) return;
    try {
      final res = await channel.request('notifications', 'list', {
        'since_id': cursor,
        'limit': 200,
      });
      final list = res['notifications'];
      if (list is! List) return;
      for (final raw in list) {
        if (raw is Map) {
          await handleEvent(channel, 'posted', {
            'notification': Map<String, dynamic>.from(raw),
          });
        }
      }
    } catch (_) {}
  }

  @override
  Future<void> handleEvent(
    SyncChannel channel,
    String event,
    Map<String, dynamic> msg,
  ) async {
    switch (event) {
      case 'posted':
        final raw = msg['notification'];
        if (raw is Map) {
          await _archiveRemote(Map<String, dynamic>.from(raw));
        }
        return;
      case 'read':
        final key = msg['key']?.toString() ?? '';
        if (key.isNotEmpty) archive?.markNotificationRead(key);
        return;
      case 'cleared':
        archive?.clearArchivedNotifications();
        return;
    }
  }

  Future<void> _archiveRemote(Map<String, dynamic> n) async {
    final id = _asInt(n['id']);
    if (id != null) await setSyncCursor(id);
    final db = archive;
    if (db == null) return;
    final key = n['key']?.toString() ?? '';
    if (key.isEmpty) return;
    db.archiveNotification(
      key: key,
      packageName: n['package']?.toString() ?? '',
      appName: n['app']?.toString() ?? '',
      title: n['title']?.toString() ?? '',
      content: n['content']?.toString() ?? '',
      timestamp: _asInt(n['timestamp']),
      category: n['category']?.toString() ?? 'general',
    );
    if (n['is_read'] == true || n['is_read'] == 1) {
      db.markNotificationRead(key);
    }
  }

  @override
  Future<void> onDeactivated(SyncChannel channel) async {
    await _sub?.cancel();
    _sub = null;
    _channel = null;
  }

  /// Fetches recent notifications archived on the host.
  Future<List<Map<String, dynamic>>> fetchRecent({int limit = 50}) async {
    final channel = _channel;
    if (channel == null) return const [];
    try {
      final res = await channel.request('notifications', 'list', {
        'limit': limit,
      });
      final list = res['notifications'];
      if (list is! List) return const [];
      return list
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Marks a host-side notification as read.
  Future<bool> markRead(String key) async {
    final channel = _channel;
    if (channel == null) return false;
    try {
      await channel.request('notifications', 'mark_read', {'key': key});
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _sub = null;
  }
}
