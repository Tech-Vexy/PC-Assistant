import 'dart:io';

import 'package:device_assistant/core/agent/context_expander.dart';
import 'package:device_assistant/core/agent/conversation_history.dart';
import 'package:device_assistant/core/agent/trajectory_journal.dart';
import 'package:device_assistant/core/agent/workspace_context.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('budgetConversationHistory', () {
    Map<String, dynamic> row(String role, String content) => {
      'role': role,
      'content': content,
    };

    test('drops empty rows and maps unknown roles to user', () {
      final turns = budgetConversationHistory([
        row('user', '   '),
        row('assistant', 'hi'),
        row('tool', 'weird'),
      ]);
      expect(turns.length, 2);
      expect(turns[1].role, 'user');
    });

    test('keeps newest maxMessages window', () {
      final rows = List.generate(
        30,
        (i) => row(i.isEven ? 'user' : 'assistant', 'msg$i'),
      );
      final turns = budgetConversationHistory(rows, maxMessages: 10);
      expect(turns.length, 10);
      expect(turns.first.text, contains('msg'));
      // After same-role merging the first kept turn may combine pairs;
      // the last turn must be the newest message.
      expect(turns.last.text, 'msg29');
    });

    test('trims oldest turns until under maxChars', () {
      final rows = [
        row('user', 'a' * 100),
        row('assistant', 'b' * 100),
        row('user', 'c' * 100),
        row('assistant', 'd' * 100),
      ];
      final turns = budgetConversationHistory(rows, maxChars: 250);
      // 400+ chars total → oldest dropped until ≤250 (merged pairs count).
      final total = turns.fold(0, (s, t) => s + t.text.length);
      expect(total, lessThanOrEqualTo(250));
      expect(turns.last.text, 'd' * 100);
    });

    test('merges consecutive same-role turns', () {
      final turns = budgetConversationHistory([
        row('user', 'one'),
        row('user', 'two'),
        row('assistant', 'reply'),
      ]);
      expect(turns.length, 2);
      expect(turns[0].text, 'one\n\ntwo');
    });
  });

  group('WorkspaceContext', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('ws_ctx_test_');
    });

    tearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    test('loads recognized files and renders system context', () async {
      await File('${dir.path}/SOUL.md').writeAsString('Be calm.');
      await File('${dir.path}/USER.md').writeAsString('Likes tea.');
      await File('${dir.path}/random.txt').writeAsString('ignored');

      final ctx = await WorkspaceContext(directory: dir).load();
      expect(ctx.loadedFiles, ['SOUL.md', 'USER.md']);
      final rendered = ctx.buildSystemContext();
      expect(rendered, contains('WORKSPACE CONTEXT FILES'));
      expect(rendered, contains('Be calm.'));
      expect(rendered, contains('Likes tea.'));
      expect(rendered, isNot(contains('random.txt')));
    });

    test('empty when no files exist', () async {
      final ctx = await WorkspaceContext(directory: dir).load();
      expect(ctx.buildSystemContext(), isEmpty);
    });

    test('skips blank files', () async {
      await File('${dir.path}/AGENTS.md').writeAsString('   \n');
      final ctx = await WorkspaceContext(directory: dir).load();
      expect(ctx.loadedFiles, isEmpty);
    });

    test('writeFile only accepts recognized names', () async {
      final ctx = WorkspaceContext(directory: dir);
      expect(await ctx.writeFile('evil.sh', 'rm -rf /'), isNull);
      final path = await ctx.writeFile('MEMORY.md', 'fact');
      expect(path, isNotNull);
      expect(ctx.contentOf('MEMORY.md'), 'fact');
    });
  });

  group('ContextExpander', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('ctx_expand_test_');
    });

    tearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    test('expands @file relative to workspace dir', () async {
      await File('${dir.path}/notes.txt').writeAsString('hello world');
      final expander = ContextExpander(workspaceDir: dir);
      final result = await expander.expand('summarize @notes.txt please');
      expect(result.text, contains('--- @file:'));
      expect(result.text, contains('hello world'));
      expect(result.text, isNot(contains('@notes.txt please')));
      expect(result.notes.single, contains('inlined'));
    });

    test('missing file leaves token and records note', () async {
      final expander = ContextExpander(workspaceDir: dir);
      final result = await expander.expand('look at @nope.txt');
      expect(result.text, 'look at @nope.txt');
      expect(result.notes.single, contains('not found'));
    });

    test('expands @url via injected fetcher', () async {
      final expander = ContextExpander(
        urlFetcher: (uri) async => 'fetched:${uri.host}',
      );
      final result = await expander.expand('read @https://example.com/x');
      expect(result.text, contains('fetched:example.com'));
      expect(result.notes.single, contains('fetched'));
    });

    test('url fetch failure leaves token untouched', () async {
      final expander = ContextExpander(urlFetcher: (uri) async => null);
      final result = await expander.expand('see @https://x.test/a');
      expect(result.text, 'see @https://x.test/a');
      expect(result.notes.single, contains('fetch failed'));
    });

    test('caps number of expansions', () async {
      await File('${dir.path}/a.txt').writeAsString('ALPHA_CONTENT');
      await File('${dir.path}/b.txt').writeAsString('BRAVO_CONTENT');
      final expander = ContextExpander(workspaceDir: dir, maxRefs: 1);
      final result = await expander.expand('@a.txt and @b.txt');
      // Only one reference expands; the other token is left as text.
      expect(result.text, contains('BRAVO_CONTENT'));
      expect(result.text, isNot(contains('ALPHA_CONTENT')));
      expect(result.text, contains('@a.txt'));
    });

    test('email-like text is not treated as a reference', () async {
      final expander = ContextExpander(workspaceDir: dir);
      final result = await expander.expand('mail me at bob@example.com');
      // example.com resolves nowhere → token preserved, note recorded.
      expect(result.text, 'mail me at bob@example.com');
    });
  });

  group('TrajectoryJournal.searchRuns', () {
    late Directory tempDir;
    late LocalDatabase db;
    late TrajectoryJournal journal;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('traj_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      journal = TrajectoryJournal(db: db);
    });

    tearDown(() async {
      db.close();
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('finds runs by prompt substring, case-insensitive', () {
      final id1 = journal.beginRun(
        agentId: 'zen',
        prompt: 'Set a timer for pasta',
      );
      journal.finishRun(id1, 'completed');
      final id2 = journal.beginRun(
        agentId: 'zen',
        prompt: 'What is the weather',
      );
      journal.finishRun(id2, 'completed');

      final hits = journal.searchRuns(query: 'TIMER');
      expect(hits.length, 1);
      expect(hits.single['id'], id1);
    });

    test('matches event payloads when includeEvents is true', () {
      final id = journal.beginRun(agentId: 'cua', prompt: 'click ok');
      journal.record(id, 'tool_call', {'tool': 'cua_act', 'target': 'Save'});
      journal.finishRun(id, 'completed');

      expect(
        journal.searchRuns(query: 'save', includeEvents: true),
        hasLength(1),
      );
      expect(journal.searchRuns(query: 'save', includeEvents: false), isEmpty);
    });

    test('empty query returns nothing', () {
      expect(journal.searchRuns(query: '   '), isEmpty);
    });
  });
}
