import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/agent/mission_engine.dart';
import 'package:device_assistant/core/agent/trajectory_journal.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/security/agent_policy_engine.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';

void main() {
  late Directory tempDir;
  late LocalDatabase db;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('agentic_test_');
    db = LocalDatabase();
    await db.initialize(baseDirectory: tempDir);
  });

  tearDown(() async {
    db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('TrajectoryJournal', () {
    test('records runs and ordered events', () {
      final journal = TrajectoryJournal(db: db);
      final runId = journal.beginRun(
        agentId: 'zen_orchestrator',
        role: 'Zen',
        model: 'test-model',
        prompt: 'hello world',
      );

      journal.record(runId, 'thought', {'text': 'thinking…'});
      journal.record(runId, 'tool_call', {'tool': 'system_status'});
      journal.finish(
        runId,
        'completed',
        kind: 'final_result',
        payload: {'output': 'done'},
      );

      final run = journal.getRun(runId);
      expect(run, isNotNull);
      expect(run!['status'], equals('completed'));
      expect(run['agent_id'], equals('zen_orchestrator'));

      final events = run['events'] as List;
      expect(events.length, equals(3));
      expect(events[0]['kind'], equals('thought'));
      expect(events[1]['kind'], equals('tool_call'));
      expect(events[2]['kind'], equals('final_result'));
      // seq ordering is monotonic
      final seqs = events.map((e) => e['seq'] as int).toList();
      expect(seqs, equals(List.generate(3, (i) => i)));
    });

    test('truncates oversized payloads', () {
      final journal = TrajectoryJournal(db: db);
      final runId = journal.beginRun(agentId: 'a', prompt: 'x' * 9000);
      journal.record(runId, 'text', {'text': 'y' * 9000});
      journal.finishRun(runId, 'completed');

      final run = journal.getRun(runId);
      expect(
        (run!['prompt'] as String).length,
        lessThanOrEqualTo(TrajectoryJournal.maxPromptChars + 1),
      );
      final events = run['events'] as List;
      final payload = events.first['payload'] as Map;
      expect(
        (payload['text'] as String).length,
        lessThanOrEqualTo(TrajectoryJournal.maxPayloadChars + 1),
      );
    });

    test('lists and filters runs', () {
      final journal = TrajectoryJournal(db: db);
      final a = journal.beginRun(agentId: 'agent_a');
      final b = journal.beginRun(agentId: 'agent_b');
      journal.finishRun(a, 'completed');
      journal.finishRun(b, 'failed');

      expect(journal.listRuns(agentId: 'agent_a').length, equals(1));
      expect(journal.listRuns(status: 'failed').length, equals(1));
      expect(journal.listRuns().length, equals(2));
    });

    test('prunes old runs with their events', () {
      final journal = TrajectoryJournal(db: db);
      final runId = journal.beginRun(agentId: 'a');
      journal.record(runId, 'note', {'x': 1});
      journal.finishRun(runId, 'completed');

      final removed = journal.prune(
        olderThanMs: DateTime.now().millisecondsSinceEpoch + 1000,
      );
      expect(removed, equals(1));
      expect(db.getAgentRun(runId), isNull);
      expect(db.getAgentRunEvents(runId), isEmpty);
    });
  });

  group('AgentPolicyEngine', () {
    test('blocks catastrophic shell commands', () {
      final policy = AgentPolicyEngine();
      final decision = policy.evaluate(
        toolName: 'run_shell_command',
        args: {'command': 'rm -rf /'},
      );
      expect(decision.allowed, isFalse);
      expect(decision.risk, equals(PolicyRisk.critical));
      expect(decision.reason, contains('catastrophic'));
    });

    test('blocks fork bombs and disk wipes', () {
      final policy = AgentPolicyEngine();
      for (final cmd in [
        ':(){ :|:& };:',
        'mkfs.ext4 /dev/sda1',
        'dd if=/dev/zero of=/dev/sda',
        'shutdown -h now',
        'chmod -R 777 /',
      ]) {
        final d = policy.evaluate(
          toolName: 'run_shell_command',
          args: {'command': cmd},
        );
        expect(d.allowed, isFalse, reason: 'should block: $cmd');
      }
    });

    test('allows normal commands', () {
      final policy = AgentPolicyEngine();
      final d = policy.evaluate(
        toolName: 'run_shell_command',
        args: {'command': 'ls -la && df -h'},
      );
      expect(d.allowed, isTrue);
    });

    test('requires confirmation for non-read-only shell commands', () {
      final policy = AgentPolicyEngine();
      final blocked = policy.evaluate(
        toolName: 'run_shell_command',
        args: {'command': 'cp report.txt backup.txt'},
      );
      expect(blocked.allowed, isFalse);
      expect(blocked.reason, contains('explicit confirmation'));

      final approved = policy.evaluate(
        toolName: 'run_shell_command',
        args: {'command': 'cp report.txt backup.txt', 'confirmed': true},
      );
      expect(approved.allowed, isTrue);
    });

    test('enforces per-tool rate limits', () {
      final policy = AgentPolicyEngine();
      // send_sms is limited to 5/min
      for (var i = 0; i < 5; i++) {
        final d = policy.evaluate(
          toolName: 'send_sms',
          args: {'phone': '123', 'message': 'hi'},
        );
        expect(d.allowed, isTrue);
      }
      final blocked = policy.evaluate(
        toolName: 'send_sms',
        args: {'phone': '123', 'message': 'hi'},
      );
      expect(blocked.allowed, isFalse);
      expect(blocked.rateLimited, isTrue);
    });

    test('unlimited tools are not rate limited', () {
      final policy = AgentPolicyEngine();
      for (var i = 0; i < 100; i++) {
        final d = policy.evaluate(toolName: 'system_status', args: {});
        expect(d.allowed, isTrue);
      }
    });

    test('classifies risk levels', () {
      final policy = AgentPolicyEngine();
      expect(
        policy
            .evaluate(toolName: 'run_shell_command', args: {'command': 'ls'})
            .risk,
        equals(PolicyRisk.high),
      );
      expect(
        policy.evaluate(toolName: 'remember', args: {}).risk,
        equals(PolicyRisk.moderate),
      );
      expect(
        policy.evaluate(toolName: 'system_status', args: {}).risk,
        equals(PolicyRisk.safe),
      );
    });

    test('computer_use shell action is scanned for catastrophic patterns', () {
      final policy = AgentPolicyEngine();
      final d = policy.evaluate(
        toolName: 'computer_use',
        args: {'action': 'shell', 'command': 'poweroff'},
      );
      expect(d.allowed, isFalse);
    });
  });

  group('MissionEngine', () {
    MissionEngine engineWith(
      Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
      executor,
    ) => MissionEngine(db: db, executeStep: executor);

    test('creates and advances a mission to completion', () async {
      final executed = <String>[];
      final engine = engineWith((tool, args) async {
        executed.add(tool);
        return {'status': 'done'};
      });

      final created = engine.createMission(
        goal: 'do things',
        steps: [
          {'tool': 'system_status', 'args': {}},
          {'tool': 'system_status', 'args': {}},
        ],
      );
      final id = created['mission_id'] as String;

      final res = await engine.advance(missionId: id);
      expect(res['status'], equals('completed'));
      expect(executed.length, equals(2));
      expect((res['mission'] as Map)['status'], equals('completed'));
    });

    test('resumes from persisted cursor across advances', () async {
      final executed = <String>[];
      final engine = engineWith((tool, args) async {
        executed.add(tool);
        return {'status': 'done'};
      });

      final id =
          (engine.createMission(
                goal: 'g',
                steps: List.generate(
                  5,
                  (i) => {'tool': 'system_status', 'args': {}},
                ),
              ))['mission_id']
              as String;

      final first = await engine.advance(missionId: id, maxSteps: 2);
      expect(first['status'], equals('advanced'));
      expect(executed.length, equals(2));

      final second = await engine.advance(missionId: id, maxSteps: 10);
      expect(second['status'], equals('completed'));
      expect(executed.length, equals(5));
    });

    test(
      'stalls on step failure and fails after max consecutive failures',
      () async {
        var calls = 0;
        final engine = engineWith((tool, args) async {
          calls++;
          if (tool == 'bad_tool') {
            return {'status': 'error', 'error': 'boom'};
          }
          return {'status': 'done'};
        });

        final id =
            (engine.createMission(
                  goal: 'g',
                  steps: [
                    {'tool': 'bad_tool', 'args': {}},
                  ],
                ))['mission_id']
                as String;

        // Each advance retries the failed step; after 3 failures → failed.
        var res = await engine.advance(missionId: id);
        expect(res['status'], equals('stalled'));
        res = await engine.advance(missionId: id);
        expect(res['status'], equals('stalled'));
        res = await engine.advance(missionId: id);
        expect(res['status'], equals('failed'));
        expect(calls, equals(3));

        // Failed missions don't advance until resumed.
        res = await engine.advance(missionId: id);
        expect(res['status'], equals('noop'));

        final resumed = engine.resume(id);
        expect(resumed['status'], equals('ok'));
        res = await engine.advance(missionId: id);
        // bad_tool still fails, but counter reset → stalled not failed
        expect(res['status'], equals('stalled'));
      },
    );

    test('pause blocks advancement until resumed', () async {
      final engine = engineWith((tool, args) async => {'status': 'done'});
      final id =
          (engine.createMission(
                goal: 'g',
                steps: [
                  {'tool': 'system_status', 'args': {}},
                ],
              ))['mission_id']
              as String;

      expect(engine.pause(id)['status'], equals('ok'));
      final res = await engine.advance(missionId: id);
      expect(res['status'], equals('noop'));
      expect(engine.resume(id)['status'], equals('ok'));
      final res2 = await engine.advance(missionId: id);
      expect(res2['status'], equals('completed'));
    });

    test('rejects invalid missions', () {
      final engine = engineWith((tool, args) async => {'status': 'done'});
      expect(
        engine.createMission(
          goal: '',
          steps: [
            {'tool': 'x', 'args': {}},
          ],
        )['status'],
        equals('error'),
      );
      expect(
        engine.createMission(goal: 'g', steps: const [])['status'],
        equals('error'),
      );
      expect(
        engine.createMission(
          goal: 'g',
          steps: [
            {'args': {}},
          ],
        )['status'],
        equals('error'),
      );
    });
  });

  group('ToolDispatcher agentic integration', () {
    late ToolDispatcher dispatcher;

    setUp(() {
      dispatcher = ToolDispatcher(db: db, guard: SensitiveAppGuard());
    });

    test('policy gate blocks catastrophic commands via dispatch', () async {
      final res = await dispatcher.dispatch(
        toolName: 'run_shell_command',
        args: {'command': 'rm -rf / --no-preserve-root'},
      );
      expect(res['status'], equals('policy_blocked'));
      expect(res['policy']['risk'], equals('critical'));
    });

    test('mission tools work end-to-end through dispatch', () async {
      final created = await dispatcher.dispatch(
        toolName: 'create_mission',
        args: {
          'goal': 'health check',
          'steps': [
            {'tool': 'system_status', 'args': {}},
            {'tool': 'list_memories', 'args': {}},
          ],
        },
      );
      expect(created['status'], equals('created'));
      final id = created['mission_id'] as String;

      final advanced = await dispatcher.dispatch(
        toolName: 'advance_mission',
        args: {'mission_id': id},
      );
      expect(advanced['status'], equals('completed'));

      final listed = await dispatcher.dispatch(
        toolName: 'list_missions',
        args: {'status': 'completed'},
      );
      expect(listed['count'], equals(1));

      final guardrails = await dispatcher.dispatch(
        toolName: 'get_agent_guardrails',
        args: {},
      );
      expect(guardrails['policy']['rate_limits'], isA<Map>());
    });

    test('trajectory journal tools are dispatchable', () async {
      final journal = TrajectoryJournal(db: db);
      final runId = journal.beginRun(agentId: 'test', prompt: 'hi');
      journal.finishRun(runId, 'completed');

      final got = await dispatcher.dispatch(
        toolName: 'get_agent_run',
        args: {'run_id': runId},
      );
      expect(got['status'], equals('found'));
      expect((got['run'] as Map)['agent_id'], equals('test'));

      final missing = await dispatcher.dispatch(
        toolName: 'get_agent_run',
        args: {'run_id': 'nope'},
      );
      expect(missing['status'], equals('not_found'));

      final runs = await dispatcher.dispatch(
        toolName: 'list_agent_runs',
        args: {'agent_id': 'test'},
      );
      expect(runs['count'], equals(1));
    });
  });
}
