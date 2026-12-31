import 'dart:async';
import 'dart:convert';

import '../../database/local_database.dart';
import '../../security/key_vault.dart';
import '../sync_channel.dart';
import '../sync_layer_host.dart';
import '../sync_session.dart';

/// Shared payload mapping for the memory/workflow sync layer.
Map<String, dynamic> memoryStatePayload(LocalDatabase db) {
  final memories = db.listMemories().map((row) {
    return {
      'key': row['key'],
      'value': row['value'],
      'category': row['category'] ?? 'general',
    };
  }).toList();
  final workflows = db.listWorkflows().map((row) {
    return {
      'name': row['name'],
      'description': row['description'],
      'steps': row['steps'] ?? <dynamic>[],
    };
  }).toList();
  return {'memories': memories, 'workflows': workflows};
}

Map<String, dynamic>? memoryItemFromMsg(Map<String, dynamic> msg) {
  final raw = msg['item'];
  return raw is Map<String, dynamic> ? raw : null;
}

/// Host side: serves memory/workflow state and applies remote mutations,
/// broadcasting `sync.memory.changed` deltas to other enabled sessions.
class MemorySyncHostLayer extends HostSyncLayer {
  final LocalDatabase database;
  final KeyVault? keyVault;

  MemorySyncHostLayer(this.database, {this.keyVault});

  @override
  String get id => 'memory';

  @override
  Future<bool> get enabled async =>
      await keyVault?.getSyncLayerEnabled(id) ?? true;

  @override
  Future<void> onActivated(SyncSocketChannel channel) async {
    final cursor = channel.cursorFor(id);
    final latest = database.latestSyncSeq(id);

    // No cursor, a cursor ahead of the journal (DB was reset/reinstalled),
    // or a gap caused by journal pruning → authoritative full snapshot.
    if (cursor == null ||
        cursor > latest ||
        (latest > 0 && cursor < database.oldestSyncSeq(id) - 1)) {
      channel.sendEvent('memory', 'state', {
        ...memoryStatePayload(database),
        'cursor': latest,
      });
      return;
    }

    if (cursor == latest) {
      // Already up to date — confirm without resending state.
      channel.sendEvent('memory', 'synced', {'cursor': latest});
      return;
    }

    // Resume: replay journaled deltas since the client's cursor, then mark
    // the sync position. If the replay hits the page limit the 'synced'
    // cursor reports the last replayed seq so the next connect continues.
    final entries = database.syncJournalSince(id, cursor);
    var replayed = cursor;
    for (final entry in entries) {
      final raw = entry['payload_json'];
      Map<String, dynamic> payload = const {};
      if (raw is String) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) payload = decoded;
        } catch (_) {}
      }
      final seq = (entry['id'] as num?)?.toInt() ?? 0;
      channel.sendEvent('memory', entry['event']?.toString() ?? '', {
        ...payload,
        'cursor': seq,
      });
      replayed = seq;
    }
    channel.sendEvent('memory', 'synced', {'cursor': replayed});
  }

  @override
  Future<void> handle(
    SyncSocketChannel channel,
    String op,
    Map<String, dynamic> msg,
  ) async {
    switch (op) {
      case 'state':
        channel.reply(
          'memory',
          msg,
          data: {
            ...memoryStatePayload(database),
            'cursor': database.latestSyncSeq(id),
          },
        );
        return;
      case 'upsert_memory':
        final item = memoryItemFromMsg(msg);
        final key = item?['key']?.toString() ?? msg['key']?.toString() ?? '';
        final value =
            item?['value']?.toString() ?? msg['value']?.toString() ?? '';
        if (key.isEmpty) {
          channel.reply('memory', msg, ok: false, error: 'key is required');
          return;
        }
        database.remember(
          key,
          value,
          category:
              item?['category']?.toString() ??
              msg['category']?.toString() ??
              'general',
        );
        channel.reply('memory', msg, data: {'status': 'done'});
        return;
      case 'delete_memory':
        final key = msg['key']?.toString() ?? '';
        if (key.isEmpty) {
          channel.reply('memory', msg, ok: false, error: 'key is required');
          return;
        }
        database.forget(key);
        channel.reply('memory', msg, data: {'status': 'done'});
        return;
      case 'upsert_workflow':
        final name = msg['name']?.toString() ?? '';
        if (name.isEmpty) {
          channel.reply('memory', msg, ok: false, error: 'name is required');
          return;
        }
        final rawSteps = msg['steps'];
        final steps = rawSteps is List
            ? rawSteps
                  .whereType<Map>()
                  .map((s) => Map<String, dynamic>.from(s))
                  .toList()
            : <Map<String, dynamic>>[];
        database.saveWorkflow(
          name,
          description: msg['description']?.toString(),
          steps: steps,
        );
        channel.reply('memory', msg, data: {'status': 'done'});
        return;
      case 'delete_workflow':
        final name = msg['name']?.toString() ?? '';
        if (name.isEmpty) {
          channel.reply('memory', msg, ok: false, error: 'name is required');
          return;
        }
        database.deleteWorkflow(name);
        channel.reply('memory', msg, data: {'status': 'done'});
        return;
      default:
        channel.reply(
          'memory',
          msg,
          ok: false,
          error: 'Unknown memory op: $op',
        );
    }
  }

  SyncLayerHost? _host;

  @override
  void bindHost(SyncLayerHost host) {
    _host = host;
    // Journal + broadcast every local mutation — including writes that did
    // not arrive over sync (tools, schedulers) — so companions can resume
    // from their cursor and never miss deltas while disconnected.
    database.onLocalMutation = _onLocalMutation;
  }

  void _onLocalMutation(
    String entity,
    String action,
    Map<String, dynamic> payload,
  ) {
    final String event;
    final Map<String, dynamic> data;
    switch ('$entity.$action') {
      case 'memory.upsert':
        event = 'memory.upserted';
        data = {'kind': 'memory', 'item': payload};
      case 'memory.delete':
        event = 'memory.deleted';
        data = {'kind': 'memory', 'key': payload['key']};
      case 'workflow.upsert':
        event = 'workflow.upserted';
        data = {'kind': 'workflow', 'item': payload};
      case 'workflow.delete':
        event = 'workflow.deleted';
        data = {'kind': 'workflow', 'name': payload['name']};
      default:
        return;
    }
    int seq;
    try {
      seq = database.appendSyncJournal(id, event, data);
    } catch (_) {
      return;
    }
    _host?.broadcast('memory', event, {...data, 'cursor': seq});
  }

  @override
  void dispose() {
    if (database.onLocalMutation == _onLocalMutation) {
      database.onLocalMutation = null;
    }
    _host = null;
  }
}

/// Client side: applies pushed memory/workflow state and deltas into the
/// local [LocalDatabase].
class MemorySyncClientLayer extends SyncLayer {
  final LocalDatabase database;
  final KeyVault? keyVault;

  MemorySyncClientLayer({required this.database, this.keyVault});

  @override
  String get id => 'memory';

  @override
  String get displayName => 'Memories & Workflows';

  @override
  Future<bool> get enabled async {
    final vault = keyVault;
    if (vault == null) return true;
    return await vault.getSyncLayerEnabled(id) ?? true;
  }

  @override
  Future<int?> get syncCursor async => await keyVault?.getSyncCursor(id);

  @override
  Future<void> setSyncCursor(int seq) async {
    await keyVault?.setSyncCursor(id, seq);
  }

  @override
  Future<void> handleEvent(
    SyncChannel channel,
    String event,
    Map<String, dynamic> msg,
  ) async {
    switch (event) {
      case 'state':
        _applyState(msg);
        await _trackCursor(msg);
        return;
      case 'synced':
        await _trackCursor(msg);
        return;
      case 'memory.upserted':
      case 'memory.deleted':
      case 'workflow.upserted':
      case 'workflow.deleted':
        _applyDelta(event, msg);
        await _trackCursor(msg);
        return;
    }
  }

  Future<void> _trackCursor(Map<String, dynamic> msg) async {
    final cursor = msg['cursor'];
    final seq = cursor is int
        ? cursor
        : cursor is num
        ? cursor.toInt()
        : int.tryParse('$cursor');
    if (seq != null) await setSyncCursor(seq);
  }

  void _applyState(Map<String, dynamic> msg) {
    final memories = msg['memories'];
    if (memories is List) {
      for (final raw in memories) {
        if (raw is! Map) continue;
        final key = raw['key']?.toString() ?? '';
        if (key.isEmpty) continue;
        database.remember(
          key,
          raw['value']?.toString() ?? '',
          category: raw['category']?.toString() ?? 'general',
        );
      }
    }
    final workflows = msg['workflows'];
    if (workflows is List) {
      for (final raw in workflows) {
        if (raw is! Map) continue;
        final name = raw['name']?.toString() ?? '';
        if (name.isEmpty) continue;
        final steps = raw['steps'];
        database.saveWorkflow(
          name,
          description: raw['description']?.toString(),
          steps: steps is List
              ? steps
                    .whereType<Map>()
                    .map((s) => Map<String, dynamic>.from(s))
                    .toList()
              : <Map<String, dynamic>>[],
        );
      }
    }
  }

  void _applyDelta(String event, Map<String, dynamic> msg) {
    final item = msg['item'];
    switch (event) {
      case 'memory.upserted':
        if (item is Map) {
          final key = item['key']?.toString() ?? '';
          if (key.isNotEmpty) {
            database.remember(
              key,
              item['value']?.toString() ?? '',
              category: item['category']?.toString() ?? 'general',
            );
          }
        }
        return;
      case 'memory.deleted':
        final key = msg['key']?.toString() ?? '';
        if (key.isNotEmpty) database.forget(key);
        return;
      case 'workflow.upserted':
        if (item is Map) {
          final name = item['name']?.toString() ?? '';
          if (name.isNotEmpty) {
            final steps = item['steps'];
            database.saveWorkflow(
              name,
              description: item['description']?.toString(),
              steps: steps is List
                  ? steps
                        .whereType<Map>()
                        .map((s) => Map<String, dynamic>.from(s))
                        .toList()
                  : <Map<String, dynamic>>[],
            );
          }
        }
        return;
      case 'workflow.deleted':
        final name = msg['name']?.toString() ?? '';
        if (name.isNotEmpty) database.deleteWorkflow(name);
        return;
    }
  }
}
