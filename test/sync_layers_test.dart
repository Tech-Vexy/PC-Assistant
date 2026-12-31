import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/security/key_vault.dart';
import 'package:device_assistant/core/sync/layers/clipboard_sync_layer.dart';
import 'package:device_assistant/core/sync/layers/file_sync_layer.dart';
import 'package:device_assistant/core/sync/layers/memory_sync_layer.dart';
import 'package:device_assistant/core/sync/layers/notification_sync_layer.dart';
import 'package:device_assistant/core/sync/sync_channel.dart';
import 'package:device_assistant/core/sync/sync_layer_host.dart';
import 'package:device_assistant/core/sync/sync_protocol.dart';

class _FakeSocket extends Fake implements WebSocket {
  final List<String> sent = <String>[];

  @override
  void add(dynamic data) {
    if (data is String) sent.add(data);
  }

  @override
  Future close([int? closeCode, String? closeReason]) async {}

  List<Map<String, dynamic>> get messages =>
      sent.map((s) => jsonDecode(s) as Map<String, dynamic>).toList();
}

void main() {
  group('sync protocol', () {
    test('round-trips layer message types', () {
      final type = syncMessageType('memory', 'state');
      expect(type, 'sync.memory.state');
      final parsed = parseSyncMessageType(type);
      expect(parsed?.layer, 'memory');
      expect(parsed?.op, 'state');
      expect(parseSyncMessageType('sync.hello'), isNull);
      expect(parseSyncMessageType('command'), isNull);
      final dotted = parseSyncMessageType('sync.memory.memory.upserted');
      expect(dotted?.layer, 'memory');
      expect(dotted?.op, 'memory.upserted');
    });
  });

  group('ClipboardSyncEngine', () {
    test('detects local changes and suppresses remote echo', () async {
      var clipboard = 'initial';
      final written = <String>[];
      final engine = ClipboardSyncEngine(
        readClipboard: () async => clipboard,
        writeClipboard: (t) async {
          clipboard = t;
          written.add(t);
        },
        pollInterval: const Duration(milliseconds: 10),
      );
      final localChanges = <String>[];
      engine.onLocalChange = localChanges.add;
      engine.start();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Baseline established; a local copy emits one event.
      clipboard = 'hello';
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(localChanges, contains('hello'));

      // Remote-applied text must not re-emit as a local change.
      final before = localChanges.length;
      await engine.applyRemote('from-peer');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(written, contains('from-peer'));
      expect(localChanges.length, before);

      engine.dispose();
    });
  });

  group('SyncLayerHost negotiation', () {
    late LocalDatabase db;
    late Directory tempDir;
    late SyncLayerHost host;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('sync_host_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      host = SyncLayerHost()
        ..register(MemorySyncHostLayer(db))
        ..register(
          FileSyncHostLayer(
            allowedRoots: [tempDir],
            approvalRequester: (_, _) async => true,
          ),
        );
    });

    tearDown(() async {
      await host.dispose();
      db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('hello intersects requested layers with registered ones', () async {
      final socket = _FakeSocket();
      await host.handleMessage(socket, {
        'type': 'sync.hello',
        'id': 'h1',
        'layers': ['memory', 'files', 'bogus'],
      });
      final ack = socket.messages.firstWhere(
        (m) => m['type'] == 'sync.hello_ack',
      );
      expect(ack['id'], 'h1');
      // MemorySyncHostLayer defaults enabled; FileSyncHostLayer is opt-in
      // (no vault pref → disabled); unregistered 'bogus' is dropped.
      expect(ack['layers'], ['memory']);
      expect(host.isLayerActive('memory'), isTrue);
      expect(host.isLayerActive('files'), isFalse);
    });

    test('memory state request replies with snapshot and upserts', () async {
      db.remember('color', 'blue', category: 'prefs');
      final socket = _FakeSocket();
      await host.handleMessage(socket, {
        'type': 'sync.hello',
        'layers': ['memory'],
      });
      socket.sent.clear();

      await host.handleMessage(socket, {
        'type': 'sync.memory.state',
        'id': 'r1',
      });
      var result = socket.messages.last;
      expect(result['type'], 'sync.memory.result');
      expect(result['id'], 'r1');
      expect(result['ok'], isNot(false));
      final data = result['data'] as Map<String, dynamic>;
      final memories = data['memories'] as List;
      expect(
        memories.any((m) => m['key'] == 'color' && m['value'] == 'blue'),
        isTrue,
      );

      await host.handleMessage(socket, {
        'type': 'sync.memory.upsert_memory',
        'id': 'r2',
        'key': 'city',
        'value': 'Berlin',
      });
      result = socket.messages.last;
      expect(result['ok'], isNot(false));
      expect(db.recall('city'), 'Berlin');
    });

    test('ops for non-negotiated layers are rejected', () async {
      final socket = _FakeSocket();
      await host.handleMessage(socket, {
        'type': 'sync.hello',
        'layers': ['memory'],
      });
      socket.sent.clear();
      await host.handleMessage(socket, {'type': 'sync.files.list', 'id': 'r9'});
      final result = socket.messages.last;
      expect(result['type'], 'sync.files.result');
      expect(result['ok'], false);
    });

    test('files layer is not granted without an explicit opt-in', () async {
      final socket = _FakeSocket();
      await host.handleMessage(socket, {
        'type': 'sync.hello',
        'layers': ['files'],
      });
      final ack = socket.messages.firstWhere(
        (m) => m['type'] == 'sync.hello_ack',
      );
      expect(ack['layers'], isEmpty);
    });
  });

  group('MemorySyncClientLayer', () {
    test('applies pushed state and deltas into local db', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'sync_client_test_',
      );
      final db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      try {
        final layer = MemorySyncClientLayer(database: db);
        // handleEvent does not touch the channel for state/delta events.
        await layer.handleEvent(_NullChannel(), 'state', {
          'memories': [
            {'key': 'k1', 'value': 'v1', 'category': 'general'},
          ],
          'workflows': [
            {
              'name': 'wf1',
              'description': 'd',
              'steps': [
                {'tool': 'x'},
              ],
            },
          ],
        });
        expect(db.recall('k1'), 'v1');
        expect(db.getWorkflow('wf1'), isNotNull);

        await layer.handleEvent(_NullChannel(), 'memory.deleted', {
          'kind': 'memory',
          'key': 'k1',
        });
        expect(db.recall('k1'), isNull);

        await layer.handleEvent(_NullChannel(), 'memory.upserted', {
          'kind': 'memory',
          'item': {'key': 'k2', 'value': 'v2'},
        });
        expect(db.recall('k2'), 'v2');
      } finally {
        db.close();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });

  group('Sync cursors & resume', () {
    late LocalDatabase db;
    late Directory tempDir;
    late SyncLayerHost host;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('sync_cursor_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      host = SyncLayerHost()..register(MemorySyncHostLayer(db));
    });

    tearDown(() async {
      await host.dispose();
      db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'journal records mutations and hello without cursor gets snapshot',
      () async {
        db.remember('a', '1');
        db.remember('b', '2');
        expect(db.latestSyncSeq('memory'), 2);
        expect(db.syncJournalSince('memory', 0), hasLength(2));

        final socket = _FakeSocket();
        await host.handleMessage(socket, {
          'type': 'sync.hello',
          'layers': ['memory'],
        });
        final state = socket.messages.firstWhere(
          (m) => m['type'] == 'sync.memory.state',
        );
        expect(state['cursor'], 2);
        expect((state['memories'] as List), hasLength(2));
      },
    );

    test('hello with cursor replays only missed deltas then synced', () async {
      db.remember('a', '1'); // seq 1
      final first = _FakeSocket();
      await host.handleMessage(first, {
        'type': 'sync.hello',
        'layers': ['memory'],
      });
      first.sent.clear();

      // Mutations while "offline".
      db.remember('b', '2'); // seq 2
      db.forget('a'); // seq 3

      // Reconnect advertising cursor=1 → only seqs 2-3 replay.
      final second = _FakeSocket();
      await host.handleMessage(second, {
        'type': 'sync.hello',
        'layers': ['memory'],
        'cursors': {'memory': 1},
      });
      final types = second.messages.map((m) => m['type']).toList();
      expect(types, isNot(contains('sync.memory.state')));
      final upsert = second.messages.firstWhere(
        (m) => m['type'] == 'sync.memory.memory.upserted',
      );
      expect(upsert['cursor'], 2);
      expect(upsert['item']['key'], 'b');
      final deleted = second.messages.firstWhere(
        (m) => m['type'] == 'sync.memory.memory.deleted',
      );
      expect(deleted['cursor'], 3);
      expect(deleted['key'], 'a');
      final synced = second.messages.last;
      expect(synced['type'], 'sync.memory.synced');
      expect(synced['cursor'], 3);
    });

    test('hello with up-to-date cursor gets synced marker only', () async {
      db.remember('a', '1');
      final socket = _FakeSocket();
      await host.handleMessage(socket, {
        'type': 'sync.hello',
        'layers': ['memory'],
        'cursors': {'memory': 1},
      });
      expect(socket.messages, hasLength(2)); // ack + synced
      expect(socket.messages.last['type'], 'sync.memory.synced');
      expect(socket.messages.last['cursor'], 1);
    });

    test('cursor ahead of journal falls back to full snapshot', () async {
      db.remember('a', '1');
      final socket = _FakeSocket();
      await host.handleMessage(socket, {
        'type': 'sync.hello',
        'layers': ['memory'],
        'cursors': {'memory': 999},
      });
      final state = socket.messages.firstWhere(
        (m) => m['type'] == 'sync.memory.state',
      );
      expect(state['cursor'], 1);
    });

    test('sync-originated mutation is journaled and broadcast', () async {
      final socket = _FakeSocket();
      await host.handleMessage(socket, {
        'type': 'sync.hello',
        'layers': ['memory'],
      });
      socket.sent.clear();

      await host.handleMessage(socket, {
        'type': 'sync.memory.upsert_memory',
        'id': 'r1',
        'key': 'city',
        'value': 'Berlin',
      });
      expect(db.recall('city'), 'Berlin');
      // Origin now receives its own delta (idempotent) carrying the seq.
      final delta = socket.messages.firstWhere(
        (m) => m['type'] == 'sync.memory.memory.upserted',
      );
      expect(delta['cursor'], 1);
      expect(db.latestSyncSeq('memory'), 1);
    });
  });

  group('NotificationSyncHostLayer', () {
    test('archives remote posts and broadcasts to other sessions', () async {
      final tempDir = await Directory.systemTemp.createTemp('sync_notif_test_');
      final db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      final host = SyncLayerHost()..register(NotificationSyncHostLayer(db));
      try {
        final socket = _FakeSocket();
        await host.handleMessage(socket, {
          'type': 'sync.hello',
          'layers': ['notifications'],
        });
        socket.sent.clear();

        await host.handleMessage(socket, {
          'type': 'sync.notifications.post',
          'id': 'n1',
          'package': 'com.example.chat',
          'title': 'Hello',
          'text': 'World',
          'timestamp': 1700000000000,
        });
        final rows = db.getArchivedNotifications();
        expect(rows, hasLength(1));
        expect(rows.first['title'], 'Hello');
        expect(rows.first['package_name'], 'com.example.chat');
      } finally {
        await host.dispose();
        db.close();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });

  group('FileSyncHostLayer path confinement', () {
    test('denies symlink escaping allowed root', () async {
      final rootDir = await Directory.systemTemp.createTemp('sync_root_');
      final outsideDir = await Directory.systemTemp.createTemp('sync_out_');
      final outsideFile = File('${outsideDir.path}/secret.txt')
        ..writeAsStringSync('top-secret');
      final link = Link('${rootDir.path}/escape.txt');
      try {
        await link.create(outsideFile.path);
      } on FileSystemException {
        await rootDir.delete(recursive: true);
        await outsideDir.delete(recursive: true);
        return;
      }

      final db = LocalDatabase();
      await db.initialize(baseDirectory: rootDir);
      final host = SyncLayerHost()
        ..register(
          FileSyncHostLayer(
            allowedRoots: [rootDir],
            keyVault: _EnabledKeyVault(),
            approvalRequester: (_, _) async => true,
          ),
        );
      try {
        final socket = _FakeSocket();
        await host.handleMessage(socket, {
          'type': 'sync.hello',
          'layers': ['files'],
        });
        socket.sent.clear();

        await host.handleMessage(socket, {
          'type': 'sync.files.pull',
          'id': 'f1',
          'path': 'escape.txt',
        });
        final reply = socket.messages.firstWhere(
          (m) => m['type'] == 'sync.files.result',
        );
        expect(reply['ok'], isFalse);
      } finally {
        await host.dispose();
        db.close();
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
        if (await outsideDir.exists()) {
          await outsideDir.delete(recursive: true);
        }
      }
    });

    test('denies ../ traversal and absolute paths outside the root', () async {
      final rootDir = await Directory.systemTemp.createTemp('sync_root_');
      final outsideDir = await Directory.systemTemp.createTemp('sync_out_');
      final outsideName = outsideDir.path.split(Platform.pathSeparator).last;
      File('${outsideDir.path}/secret.txt').writeAsStringSync('top-secret');
      File('${rootDir.path}/inside.txt').writeAsStringSync('hello');

      final db = LocalDatabase();
      await db.initialize(baseDirectory: rootDir);
      final host = SyncLayerHost()
        ..register(
          FileSyncHostLayer(
            allowedRoots: [rootDir],
            keyVault: _EnabledKeyVault(),
            approvalRequester: (_, _) async => true,
          ),
        );
      try {
        final socket = _FakeSocket();
        await host.handleMessage(socket, {
          'type': 'sync.hello',
          'layers': ['files'],
        });
        socket.sent.clear();

        Future<Map<String, dynamic>> pull(String path, String id) async {
          socket.sent.clear();
          await host.handleMessage(socket, {
            'type': 'sync.files.pull',
            'id': id,
            'path': path,
          });
          return socket.messages.firstWhere(
            (m) => m['type'] == 'sync.files.result' && m['id'] == id,
          );
        }

        // Relative traversal escaping the allowed root.
        var reply = await pull('../$outsideName/secret.txt', 't1');
        expect(reply['ok'], isFalse);

        // Absolute path outside the allowed root.
        reply = await pull('${outsideDir.path}/secret.txt', 't2');
        expect(reply['ok'], isFalse);

        // Positive control: a file inside the root still pulls fine.
        reply = await pull('inside.txt', 't3');
        expect(reply['ok'], isNot(false));
      } finally {
        await host.dispose();
        db.close();
        if (await rootDir.exists()) await rootDir.delete(recursive: true);
        if (await outsideDir.exists()) {
          await outsideDir.delete(recursive: true);
        }
      }
    });
  });
}

class _EnabledKeyVault extends KeyVault {
  @override
  Future<bool?> getSyncLayerEnabled(String layerId) async => true;
}

class _NullChannel implements SyncChannel {
  @override
  void sendEvent(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
  ]) => throw UnimplementedError();

  @override
  Future<Map<String, dynamic>> request(
    String layer,
    String op, [
    Map<String, dynamic> data = const {},
    Duration? timeout,
  ]) => throw UnimplementedError();
}
