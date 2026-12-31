import 'dart:io';

import 'package:device_assistant/core/agent/workflow_pattern_miner.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/memory/memory_extractor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WorkflowPatternMiner', () {
    late Directory tempDir;
    late LocalDatabase db;
    late WorkflowPatternMiner miner;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('miner_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      miner = WorkflowPatternMiner(db: db);
    });

    tearDown(() async {
      db.close();
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    /// Journals a completed run containing the given tool calls.
    void addRun(
      String id, {
      required List<Map<String, dynamic>> tools,
      String prompt = 'do the morning routine',
      Map<String, dynamic>? badResult,
    }) {
      db.saveAgentRun(runId: id, agentId: 'zen_orchestrator', prompt: prompt);
      var seq = 0;
      for (final t in tools) {
        db.appendAgentRunEvent(
          runId: id,
          seq: seq++,
          kind: 'tool_call',
          payload: {
            'tool': t['tool'],
            'args': t['args'] ?? <String, dynamic>{},
            'result': badResult ?? {'status': 'ok'},
          },
        );
      }
      db.completeAgentRun(id, 'completed');
    }

    List<Map<String, dynamic>> routine({String url = 'example.com'}) => [
      {
        'tool': 'open_url',
        'args': {'url': url},
      },
      {
        'tool': 'set_volume',
        'args': {'level': 30},
      },
    ];

    test('saves a workflow after minOccurrences identical runs', () async {
      for (var i = 0; i < 3; i++) {
        addRun('run_$i', tools: routine());
      }

      final saved = await miner.mine();
      expect(saved, hasLength(1));
      expect(saved.first.name, startsWith('auto_'));
      expect(saved.first.occurrences, 3);
      expect(saved.first.steps.map((s) => s['tool']), [
        'open_url',
        'set_volume',
      ]);

      // Persisted to both the executable workflows table and the skill store.
      expect(db.getWorkflow(saved.first.name), isNotNull);
      expect(db.getWorkflowSkill(saved.first.name), isNotNull);

      // Second mine is a no-op — the pattern is recorded.
      expect(await miner.mine(), isEmpty);
    });

    test('does not save below the occurrence threshold', () async {
      for (var i = 0; i < 2; i++) {
        addRun('run_$i', tools: routine());
      }
      expect(await miner.mine(), isEmpty);
      expect(db.listWorkflows(), isEmpty);
    });

    test('ignores runs whose tool results failed', () async {
      addRun('good_1', tools: routine());
      addRun('good_2', tools: routine());
      addRun('bad', tools: routine(), badResult: {'error': 'boom'});
      expect(await miner.mine(), isEmpty);
    });

    test('meta tools are stripped from mined sequences', () async {
      final tools = [
        {
          'tool': 'recall',
          'args': {'query': 'x'},
        },
        {
          'tool': 'open_application',
          'args': {'name': 'music'},
        },
        {
          'tool': 'remember',
          'args': {'key': 'k', 'value': 'v'},
        },
        {
          'tool': 'set_volume',
          'args': {'level': 20},
        },
      ];
      for (var i = 0; i < 3; i++) {
        addRun('meta_$i', tools: tools, prompt: 'play some music quietly');
      }
      final saved = await miner.mine();
      expect(saved, hasLength(1));
      expect(saved.first.steps.map((s) => s['tool']), [
        'open_application',
        'set_volume',
      ]);
    });

    test('different arguments produce different signatures', () async {
      addRun('a', tools: routine(url: 'a.com'));
      addRun('b', tools: routine(url: 'b.com'));
      addRun('c', tools: routine(url: 'c.com'));
      expect(await miner.mine(), isEmpty);
    });

    test('skips sequences already covered by an existing workflow', () async {
      db.saveWorkflow('my_routine', description: 'manual', steps: routine());
      for (var i = 0; i < 3; i++) {
        addRun('dup_$i', tools: routine());
      }
      expect(await miner.mine(), isEmpty);
      // No auto_ duplicate was created.
      expect(db.listWorkflows().map((w) => w['name']), ['my_routine']);
    });

    test('single-tool runs are not mined', () async {
      for (var i = 0; i < 3; i++) {
        addRun(
          'single_$i',
          tools: [
            {
              'tool': 'open_url',
              'args': {'url': 'x.com'},
            },
          ],
        );
      }
      expect(await miner.mine(), isEmpty);
    });
  });

  group('MemoryExtractor.parseExtractionPayload', () {
    test('parses structured memories with category and importance', () {
      final out = MemoryExtractor.parseExtractionPayload('''
        {"memories": [
          {"text": "User prefers concise answers", "category": "preference", "importance": 0.8},
          {"text": "User lives in Berlin", "category": "location", "importance": 0.7}
        ]}
      ''');
      expect(out, hasLength(2));
      expect(out[0].category, 'preference');
      expect(out[0].importance, 0.8);
      expect(out[1].category, 'location');
    });

    test('still accepts legacy plain-string memories', () {
      final out = MemoryExtractor.parseExtractionPayload(
        '{"memories": ["User likes tea", "User codes in Dart"]}',
      );
      expect(out, hasLength(2));
      expect(out[0].category, 'general');
      expect(out[0].importance, 0.6);
    });

    test('invalid category falls back to general; importance is clamped', () {
      final out = MemoryExtractor.parseExtractionPayload('''
        {"memories": [
          {"text": "Fact", "category": "bogus", "importance": 5.0},
          {"text": "Fact2", "importance": 0.1}
        ]}
      ''');
      expect(out[0].category, 'general');
      expect(out[0].importance, 0.95);
      expect(out[1].importance, 0.3);
    });

    test('returns empty on malformed payloads', () {
      expect(MemoryExtractor.parseExtractionPayload('no json'), isEmpty);
      expect(
        MemoryExtractor.parseExtractionPayload('{"memories": {}}'),
        isEmpty,
      );
      expect(MemoryExtractor.parseExtractionPayload(''), isEmpty);
    });
  });
}
