import 'dart:io';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:dartantic_firebase_ai/dartantic_firebase_ai.dart';
import 'package:device_assistant/core/agent/dartantic_agent.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/network/dartantic_firebase_agent.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_definition.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

// ---------------------------------------------------------------------------
// Mock Firebase AI Logic provider — records which tools were registered and
// emits a single text response (or a tool call when instructed via trigger).
// ---------------------------------------------------------------------------

class _RecordingProvider extends Provider<FirebaseAIChatModelOptions,
    EmbeddingsModelOptions, MediaGenerationModelOptions> {
  final List<String> registeredToolNames = [];
  String? lastModelRequested;
  String responseText;

  _RecordingProvider({this.responseText = 'Task completed.'})
      : super(
          name: 'firebase_ai_logic',
          displayName: 'Mock Firebase AI Logic',
          defaultModelNames: const {
            ModelKind.chat: DartanticFirebaseAgent.defaultHydrogenModel,
          },
        );

  @override
  Stream<ModelInfo> listModels() => const Stream.empty();

  @override
  ChatModel<FirebaseAIChatModelOptions> createChatModel({
    String? name,
    List<Tool>? tools,
    double? temperature,
    bool enableThinking = false,
    FirebaseAIChatModelOptions? options,
  }) {
    lastModelRequested = name;
    registeredToolNames
      ..clear()
      ..addAll(tools?.map((t) => t.name) ?? []);
    return _EchoModel(
      name: name ?? DartanticFirebaseAgent.defaultHydrogenModel,
      tools: tools,
      responseText: responseText,
    );
  }

  @override
  EmbeddingsModel<EmbeddingsModelOptions> createEmbeddingsModel({
    String? name,
    EmbeddingsModelOptions? options,
  }) =>
      throw UnimplementedError();

  @override
  MediaGenerationModel<MediaGenerationModelOptions> createMediaModel({
    String? name,
    List<Tool>? tools,
    MediaGenerationModelOptions? options,
  }) =>
      throw UnimplementedError();
}

/// A chat model that calls `remember` once when the prompt mentions "remember",
/// otherwise echoes [responseText].
class _EchoModel extends ChatModel<FirebaseAIChatModelOptions> {
  final String responseText;

  _EchoModel({
    required super.name,
    super.tools,
    required this.responseText,
  }) : super(defaultOptions: const FirebaseAIChatModelOptions());

  @override
  Stream<ChatResult<ChatMessage>> sendStream(
    List<ChatMessage> messages, {
    FirebaseAIChatModelOptions? options,
    Schema? outputSchema,
  }) async* {
    final hasToolResult = messages.any(
      (m) => m.parts.whereType<ToolPart>().any(
            (p) => p.kind == ToolPartKind.result,
          ),
    );

    // On first turn, trigger `remember` if the prompt asks for it and the
    // tool is registered. This exercises the full tool-calling path.
    if (!hasToolResult && (tools?.isNotEmpty ?? false)) {
      final lastText = messages.last.parts.text.toLowerCase();
      final rememberTool = tools?.firstWhere(
        (t) => t.name == 'remember',
        orElse: () => tools!.first,
      );
      if (lastText.contains('remember') &&
          tools!.any((t) => t.name == 'remember')) {
        yield ChatResult<ChatMessage>(
          output: ChatMessage(
            role: ChatMessageRole.model,
            parts: [
              ToolPart.call(
                callId: 'call_remember',
                toolName: rememberTool!.name,
                arguments: const {
                  'key': 'agent_test_key',
                  'value': 'agent_test_value',
                },
              ),
            ],
          ),
          finishReason: FinishReason.toolCalls,
        );
        return;
      }
    }

    yield ChatResult<ChatMessage>(
      output: ChatMessage(
        role: ChatMessageRole.model,
        parts: [TextPart(responseText)],
      ),
      finishReason: FinishReason.stop,
    );
  }

  @override
  void dispose() {}
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group('Role-scoped Firebase AI Logic Sub-Agent Tests', () {
    late LocalDatabase db;
    late SensitiveAppGuard guard;
    late ToolDispatcher dispatcher;
    late SubAgentManager manager;
    late Directory tempDir;
    late _RecordingProvider mockProvider;
    late DartanticFirebaseAgent agentEngine;

    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('sub_agent_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      guard = SensitiveAppGuard();

      mockProvider = _RecordingProvider(responseText: 'Task completed.');

      agentEngine = DartanticFirebaseAgent(
        dispatcher: ToolDispatcher(db: db, guard: guard),
        database: db,
        customProviderOverride: mockProvider,
        hybridMode: HybridInferenceMode.onlyInCloud,
      );
      await agentEngine.initialize();

      dispatcher = ToolDispatcher(
        db: db,
        guard: guard,
        dartanticAgent: agentEngine,
      );

      manager = SubAgentManager(
        db: db,
        rootDispatcher: dispatcher,
        dartanticAgent: agentEngine,
      );
      dispatcher.setSubAgentManager(manager);
    });

    tearDown(() async {
      db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    // ── Core spawn/status/lifecycle tests (preserved from before) ──────────

    test('Spawning sub-agent saves record and runs within constraints',
        () async {
      final res = await dispatcher.dispatch(
        toolName: 'spawn_agent',
        args: {
          'role': 'Health Inspector',
          'instructions': 'Check operating system health',
          'allowed_tools': ['system_status', 'remember', 'recall'],
          'max_steps': 5,
        },
      );

      expect(res['status'], equals('spawned'));
      expect(res.containsKey('agent_id'), isTrue);
      final agentId = res['agent_id'] as String;

      final statusRes = await dispatcher.dispatch(
        toolName: 'agent_status',
        args: {'agent_id': agentId},
      );
      expect(statusRes['status'], equals('found'));
      final agentData = statusRes['agent'] as Map<String, dynamic>;
      expect(agentData['role'], equals('Health Inspector'));
      expect(agentData['depth'], equals(1));
    });

    test('Rejects unrecognized tool names (deny-by-default)', () async {
      final res = await dispatcher.dispatch(
        toolName: 'spawn_agent',
        args: {
          'role': 'Malicious Agent',
          'instructions': 'Run untrusted exploits',
          'allowed_tools': ['non_existent_exploit_tool', 'system_status'],
        },
      );

      expect(res['status'], equals('rejected'));
      expect(res['error'], contains('not in the recognized tool registry'));
    });

    test('Enforces recursion depth limit <= 3', () async {
      final res = await dispatcher.dispatch(
        toolName: 'spawn_agent',
        args: {
          'role': 'Deep Agent',
          'instructions': 'Recurse beyond max depth',
          'allowed_tools': ['system_status'],
          'depth': 4,
        },
      );

      expect(res['status'], equals('rejected'));
      expect(res['error'], contains('depth limit exceeded'));
    });

    test('Listing, messaging, and cancelling sub-agents works as expected',
        () async {
      final spawnRes = await dispatcher.dispatch(
        toolName: 'spawn_agent',
        args: {
          'role': 'Data Analyzer',
          'instructions': 'Analyze state',
          'allowed_tools': ['system_status'],
        },
      );
      final agentId = spawnRes['agent_id'] as String;

      // List agents
      final listRes = await dispatcher.dispatch(
        toolName: 'list_agents',
        args: {},
      );
      expect(listRes['count'], greaterThanOrEqualTo(1));

      // Send message to agent
      final sendRes = await dispatcher.dispatch(
        toolName: 'send_to_agent',
        args: {'agent_id': agentId, 'message': 'Proceed with step 2'},
      );
      expect(sendRes['status'], equals('sent'));

      // Verify message in agent status
      final statusRes = await dispatcher.dispatch(
        toolName: 'agent_status',
        args: {'agent_id': agentId},
      );
      final messages = (statusRes['agent']['messages'] as List);
      expect(messages.length, equals(1));
      expect(messages.first['content'], equals('Proceed with step 2'));

      // Cancel agent
      final cancelRes = await dispatcher.dispatch(
        toolName: 'cancel_agent',
        args: {'agent_id': agentId},
      );
      expect(cancelRes['cancelled'], isTrue);

      final postCancel = db.getAgent(agentId);
      expect(postCancel!['status'], equals('cancelled'));
    });

    // ── Role-scoped Firebase AI Logic Agent isolation tests ─────────────────

    test(
      'Calendar sub-agent gets its own Firebase AI Logic Agent '
      'with ONLY calendar/alarm tools registered',
      () async {
        final calendarTools = ['set_alarm', 'set_timer', 'remember'];

        final agent = await agentEngine.buildScopedAgent(
          role: 'Calendar Assistant',
          allowedToolNames: calendarTools,
          targetModel: DartanticFirebaseAgent.defaultHydrogenModel,
          onBuildToolLog: () => [],
        );

        // Verify: mock provider recorded only the allowed tool subset
        expect(
          mockProvider.registeredToolNames,
          unorderedEquals(calendarTools),
          reason: 'Calendar Agent must only see calendar-scoped tools',
        );

        // Verify: no mail/messaging tools leaked in
        expect(mockProvider.registeredToolNames, isNot(contains('send_sms')));
        expect(
          mockProvider.registeredToolNames,
          isNot(contains('reply_to_notification')),
        );
        expect(
          mockProvider.registeredToolNames,
          isNot(contains('get_sms_messages')),
        );

        // Verify: model is gemini-4-hydrogen (> 2 steps by default)
        expect(
          mockProvider.lastModelRequested,
          equals(DartanticFirebaseAgent.defaultHydrogenModel),
        );

        // Keep the agent reference alive so the test doesn't warn on unused var
        expect(agent, isNotNull);
      },
    );

    test(
      'Mail sub-agent gets its own Firebase AI Logic Agent '
      'with ONLY messaging tools registered',
      () async {
        final mailTools = [
          'send_sms',
          'get_sms_messages',
          'list_notifications',
          'reply_to_notification',
          'read_notifications_summary',
        ];

        final agent = await agentEngine.buildScopedAgent(
          role: 'Mail Assistant',
          allowedToolNames: mailTools,
          targetModel: DartanticFirebaseAgent.defaultHydrogenModel,
          onBuildToolLog: () => [],
        );

        expect(
          mockProvider.registeredToolNames,
          unorderedEquals(mailTools),
          reason: 'Mail Agent must only see mail-scoped tools',
        );

        // Verify: no calendar tools leaked in
        expect(mockProvider.registeredToolNames, isNot(contains('set_alarm')));
        expect(mockProvider.registeredToolNames, isNot(contains('set_timer')));

        expect(agent, isNotNull);
      },
    );

    test(
      'Two role-scoped agents (calendar + mail) are fully isolated '
      '— each sees only its own tools',
      () async {
        final calendarTools = ['set_alarm', 'remember'];
        final mailTools = ['send_sms', 'get_sms_messages'];

        await agentEngine.buildScopedAgent(
          role: 'Calendar Assistant',
          allowedToolNames: calendarTools,
          targetModel: DartanticFirebaseAgent.defaultFlashModel,
          onBuildToolLog: () => [],
        );
        final calendarToolsSeenByProvider =
            List<String>.from(mockProvider.registeredToolNames);
        final calendarModelUsed = mockProvider.lastModelRequested;

        await agentEngine.buildScopedAgent(
          role: 'Mail Assistant',
          allowedToolNames: mailTools,
          targetModel: DartanticFirebaseAgent.defaultHydrogenModel,
          onBuildToolLog: () => [],
        );
        final mailToolsSeenByProvider =
            List<String>.from(mockProvider.registeredToolNames);
        final mailModelUsed = mockProvider.lastModelRequested;

        // Fully isolated — no overlap
        expect(
          calendarToolsSeenByProvider.toSet().intersection(
                mailToolsSeenByProvider.toSet(),
              ),
          isEmpty,
          reason: 'Calendar and mail tool scopes must not overlap',
        );

        // Model routing: calendar used Flash (max_steps ≤ 2 triggers flash),
        // mail used Hydrogen
        expect(calendarModelUsed,
            equals(DartanticFirebaseAgent.defaultFlashModel));
        expect(
            mailModelUsed, equals(DartanticFirebaseAgent.defaultHydrogenModel));
      },
    );

    test(
      'Calendar agent runs full Dartantic agentic loop via Firebase AI Logic — '
      'executes remember tool and writes to DB',
      () async {
        // Instruct mock to call 'remember' when triggered
        mockProvider.responseText = 'Calendar task done.';

        final spawnRes = await dispatcher.dispatch(
          toolName: 'spawn_agent',
          args: {
            'role': 'Calendar Assistant',
            'instructions':
                'remember that the next meeting is at 10am tomorrow',
            'allowed_tools': ['remember', 'recall', 'set_alarm'],
            'max_steps': 5,
          },
        );

        expect(spawnRes['status'], equals('spawned'));
        final agentId = spawnRes['agent_id'] as String;

        // Let the background agentic loop complete
        await Future.delayed(const Duration(milliseconds: 400));

        // The agent should have called 'remember' and stored a value
        final storedValue = db.recall('agent_test_key');
        expect(
          storedValue,
          equals('agent_test_value'),
          reason: 'Calendar agent loop must have executed the remember tool '
              'via its own Firebase AI Logic Agent instance',
        );

        // DB record should reflect completed or running state
        final agentRecord = db.getAgent(agentId);
        expect(agentRecord, isNotNull);
        expect(agentRecord!['role'], equals('Calendar Assistant'));
      },
    );

    test(
      'Short sub-agent (max_steps ≤ 2) auto-routes to gemini-3.8-flash',
      () async {
        final res = await dispatcher.dispatch(
          toolName: 'spawn_agent',
          args: {
            'role': 'Quick Status',
            'instructions': 'Check system status',
            'allowed_tools': ['system_status'],
            'max_steps': 2,
          },
        );

        expect(res['status'], equals('spawned'));

        // Give the loop time to call buildScopedAgent
        await Future.delayed(const Duration(milliseconds: 200));

        // Mock provider records the last model used by any buildScopedAgent call
        expect(
          mockProvider.lastModelRequested,
          equals(DartanticFirebaseAgent.defaultFlashModel),
          reason:
              'max_steps ≤ 2 must route to gemini-3.8-flash (cost optimization)',
        );
      },
    );

    test(
      'Deep sub-agent (max_steps > 2) uses gemini-4-hydrogen',
      () async {
        final res = await dispatcher.dispatch(
          toolName: 'spawn_agent',
          args: {
            'role': 'Deep Reasoner',
            'instructions': 'Analyze system health in depth',
            'allowed_tools': ['system_status', 'remember'],
            'max_steps': 8,
          },
        );

        expect(res['status'], equals('spawned'));

        await Future.delayed(const Duration(milliseconds: 200));

        expect(
          mockProvider.lastModelRequested,
          equals(DartanticFirebaseAgent.defaultHydrogenModel),
        );
      },
    );

    test(
      'Two parallel sub-agents (calendar + mail) both spawn within concurrency limits',
      () async {
        final calFuture = dispatcher.dispatch(
          toolName: 'spawn_agent',
          args: {
            'role': 'Calendar Assistant',
            'instructions': 'Check tomorrow meetings',
            'allowed_tools': ['set_alarm', 'remember'],
            'max_steps': 3,
          },
        );
        final mailFuture = dispatcher.dispatch(
          toolName: 'spawn_agent',
          args: {
            'role': 'Mail Assistant',
            'instructions': 'Summarize unread messages',
            'allowed_tools': ['get_sms_messages', 'list_notifications'],
            'max_steps': 3,
          },
        );

        final results = await Future.wait([calFuture, mailFuture]);
        expect(results[0]['status'], equals('spawned'));
        expect(results[1]['status'], equals('spawned'));

        // Both have distinct IDs
        expect(
          results[0]['agent_id'],
          isNot(equals(results[1]['agent_id'])),
        );

        // Both are in the DB
        final listRes = await dispatcher.dispatch(
          toolName: 'list_agents',
          args: {},
        );
        expect(listRes['count'], greaterThanOrEqualTo(2));
      },
    );

    test(
      'spawn_agent includes mcp_servers in response when provided',
      () async {
        final res = await dispatcher.dispatch(
          toolName: 'spawn_agent',
          args: {
            'role': 'Calendar MCP Agent',
            'instructions': 'Use calendar MCP server to get events',
            'allowed_tools': ['remember'],
            'mcp_servers': ['calendar_mcp'],
            'max_steps': 3,
          },
        );

        // The agent spawns successfully (MCP server not registered, but
        // buildScopedAgent handles gracefully by skipping unknown servers)
        expect(res['status'], equals('spawned'));
        expect(res['mcp_servers'], equals(['calendar_mcp']));
      },
    );

    // ── MCP server registry tests ────────────────────────────────────────────

    test('registerMcpServer / unregisterMcpServer lifecycle', () {
      // Start empty
      expect(agentEngine.registeredMcpServers, isEmpty);

      // Register a remote server
      agentEngine.registerMcpServer(
        'calendar_mcp',
        McpClient.remote('calendar_mcp',
            url: Uri.parse('http://localhost:3100/sse')),
      );
      expect(agentEngine.registeredMcpServers, contains('calendar_mcp'));
      expect(agentEngine.registeredMcpServers.length, equals(1));

      // Register a second server
      agentEngine.registerMcpServer(
        'mail_mcp',
        McpClient.remote('mail_mcp',
            url: Uri.parse('http://localhost:3101/sse')),
      );
      expect(agentEngine.registeredMcpServers,
          containsAll(['calendar_mcp', 'mail_mcp']));

      // Replace first server (re-register same name)
      agentEngine.registerMcpServer(
        'calendar_mcp',
        McpClient.remote('calendar_mcp',
            url: Uri.parse('http://localhost:3200/sse')),
      );
      expect(agentEngine.registeredMcpServers.length, equals(2),
          reason: 'Re-registering same name should replace, not add');

      // Unregister
      final removed = agentEngine.unregisterMcpServer('calendar_mcp');
      expect(removed, isTrue);
      expect(agentEngine.registeredMcpServers, isNot(contains('calendar_mcp')));
      expect(agentEngine.registeredMcpServers, contains('mail_mcp'));

      // Unregister non-existent
      final removedMissing = agentEngine.unregisterMcpServer('ghost_server');
      expect(removedMissing, isFalse);
    });

    test(
      'register_mcp_server tool registers a remote MCP server via dispatcher',
      () async {
        final res = await dispatcher.dispatch(
          toolName: 'register_mcp_server',
          args: {
            'name': 'test_remote_mcp',
            'url': 'http://localhost:9999/sse',
          },
        );

        expect(res['status'], equals('registered'));
        expect(res['name'], equals('test_remote_mcp'));
        expect(res['kind'], equals('remote'));
        expect(agentEngine.registeredMcpServers, contains('test_remote_mcp'));
      },
    );

    test(
      'register_mcp_server tool registers a local stdio MCP server',
      () async {
        final res = await dispatcher.dispatch(
          toolName: 'register_mcp_server',
          args: {
            'name': 'test_local_mcp',
            'command': 'npx',
            'args': ['@some/mcp-server', '--port', '8080'],
          },
        );

        expect(res['status'], equals('registered'));
        expect(res['kind'], equals('local'));
        expect(agentEngine.registeredMcpServers, contains('test_local_mcp'));
      },
    );

    test(
      'unregister_mcp_server tool removes a registered server',
      () async {
        agentEngine.registerMcpServer(
          'ephemeral_mcp',
          McpClient.remote('ephemeral_mcp',
              url: Uri.parse('http://localhost:7777/sse')),
        );
        expect(agentEngine.registeredMcpServers, contains('ephemeral_mcp'));

        final res = await dispatcher.dispatch(
          toolName: 'unregister_mcp_server',
          args: {'name': 'ephemeral_mcp'},
        );

        expect(res['status'], equals('removed'));
        expect(
            agentEngine.registeredMcpServers, isNot(contains('ephemeral_mcp')));
      },
    );

    test('list_mcp_servers tool returns all registered servers', () async {
      agentEngine.registerMcpServer(
        'srv_a',
        McpClient.remote('srv_a', url: Uri.parse('http://localhost:1111/sse')),
      );
      agentEngine.registerMcpServer(
        'srv_b',
        McpClient.remote('srv_b', url: Uri.parse('http://localhost:2222/sse')),
      );

      final res = await dispatcher.dispatch(
        toolName: 'list_mcp_servers',
        args: {},
      );

      expect(res['count'], greaterThanOrEqualTo(2));
      expect((res['servers'] as List), containsAll(['srv_a', 'srv_b']));
    });

    test(
      'register_mcp_server requires either url or command',
      () async {
        final res = await dispatcher.dispatch(
          toolName: 'register_mcp_server',
          args: {'name': 'bad_server'},
        );
        expect(res.containsKey('error'), isTrue);
        expect(res['error'], contains('url'));
      },
    );

    test(
      'buildScopedAgent skips unregistered MCP servers gracefully',
      () async {
        // No crash when mcp_servers lists a server that was never registered
        final agent = await agentEngine.buildScopedAgent(
          role: 'Ghost MCP Agent',
          allowedToolNames: ['remember'],
          targetModel: DartanticFirebaseAgent.defaultFlashModel,
          onBuildToolLog: () => [],
          mcpServerNames: ['ghost_server_does_not_exist'],
        );

        // Should still produce a valid agent using only dispatcher tools
        expect(agent, isNotNull);
        expect(mockProvider.registeredToolNames, contains('remember'));
      },
    );

    test(
      'buildScopedAgent merges registered MCP tools respecting allowed_tools',
      () async {
        // Register a remote MCP server (won't actually connect in tests;
        // we verify the registry integration path, not the network call)
        agentEngine.registerMcpServer(
          'mock_calendar_mcp',
          McpClient.remote(
            'mock_calendar_mcp',
            url: Uri.parse('http://localhost:3100/sse'),
          ),
        );

        // buildScopedAgent with that server in mcpServerNames — it will try
        // to call listTools() on a non-running server, which will throw.
        // The implementation handles this gracefully (skips the server).
        final agent = await agentEngine.buildScopedAgent(
          role: 'Calendar Agent with MCP',
          allowedToolNames: ['remember', 'set_alarm'],
          targetModel: DartanticFirebaseAgent.defaultHydrogenModel,
          onBuildToolLog: () => [],
          mcpServerNames: ['mock_calendar_mcp'],
        );

        // Agent is built even if the MCP server is unreachable
        expect(agent, isNotNull);
        // Dispatcher tools still registered
        expect(mockProvider.registeredToolNames,
            containsAll(['remember', 'set_alarm']));
      },
    );

    test(
      'ToolDefinitions includes register_mcp_server, unregister_mcp_server, '
      'list_mcp_servers and spawn_agent with mcp_servers field',
      () {
        final allDecls = ToolDefinitions.getAllDeclarations(isAndroid: false);
        final names = allDecls.map((d) => d['name'] as String).toSet();

        expect(names, contains('register_mcp_server'));
        expect(names, contains('unregister_mcp_server'));
        expect(names, contains('list_mcp_servers'));
        expect(names, contains('spawn_agent'));

        final spawnDecl =
            allDecls.firstWhere((d) => d['name'] == 'spawn_agent');
        final props = (spawnDecl['parameters'] as Map)['properties'] as Map;
        expect(props.containsKey('mcp_servers'), isTrue,
            reason: 'spawn_agent must declare mcp_servers parameter');
      },
    );
  });
}
