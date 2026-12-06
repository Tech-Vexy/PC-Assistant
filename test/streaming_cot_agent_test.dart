import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:device_assistant/core/agent/agent_thought_bus.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/memory/memory_extractor.dart';
import 'package:device_assistant/core/network/cloud_inference_agent.dart';
import 'package:device_assistant/core/network/llm_client.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';
import 'package:device_assistant/features/ui/screens/chat_tab.dart' as ui;
import 'package:device_assistant/features/ui/theme/zen_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _SseMockHttpClient extends http.BaseClient {
  final List<String> sseLines;
  Uri? requestedUri;
  Map<String, dynamic>? requestedBody;

  _SseMockHttpClient(this.sseLines);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requestedUri = request.url;
    if (request is http.Request) {
      requestedBody = jsonDecode(request.body) as Map<String, dynamic>;
    }
    final byteStream = Stream<List<int>>.fromIterable(
      sseLines.map((l) => utf8.encode('$l\n')),
    );
    return http.StreamedResponse(byteStream, 200);
  }
}

class _StreamingThinkingProvider extends Provider<OpenAIChatOptions,
    EmbeddingsModelOptions, MediaGenerationModelOptions> {
  bool lastEnableThinking = false;

  _StreamingThinkingProvider()
      : super(
          name: 'streaming_thinking_mock',
          displayName: 'Streaming Thinking Mock',
          defaultModelNames: const {
            ModelKind.chat: CloudInferenceAgent.defaultPrimaryModel,
          },
        );

  @override
  Stream<ModelInfo> listModels() => const Stream.empty();

  @override
  ChatModel<OpenAIChatOptions> createChatModel({
    String? name,
    List<Tool>? tools,
    double? temperature,
    bool enableThinking = false,
    OpenAIChatOptions? options,
  }) {
    lastEnableThinking = enableThinking;
    return _StreamingThinkingChatModel(
      name: name ?? CloudInferenceAgent.defaultPrimaryModel,
      tools: tools,
      temperature: temperature,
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

class _StreamingThinkingChatModel extends ChatModel<OpenAIChatOptions> {
  _StreamingThinkingChatModel({
    required super.name,
    super.tools,
    super.temperature,
  }) : super(defaultOptions: const OpenAIChatOptions());

  @override
  Stream<ChatResult<ChatMessage>> sendStream(
    List<ChatMessage> messages, {
    OpenAIChatOptions? options,
    Schema? outputSchema,
  }) async* {
    yield ChatResult<ChatMessage>(
      output: ChatMessage(
        role: ChatMessageRole.model,
        parts: [
          ThinkingPart(
            '**Inspecting Window State**\n'
            'Checking open desktop windows first. ',
          ),
        ],
      ),
    );
    yield ChatResult<ChatMessage>(
      output: ChatMessage(
        role: ChatMessageRole.model,
        parts: [TextPart('Here is your window summary.')],
      ),
      finishReason: FinishReason.stop,
    );
  }

  @override
  void dispose() {}
}

void main() {
  group('AgentThoughtBus & ThoughtCondenser Tests', () {
    test('condenses Markdown headings and strips JSON/code for spoken CoT', () {
      const raw = '**Inspecting Active Window**\n'
          'Calling `cua_get_window_state` with {"window_id": 42}. '
          'Next I will summarize the browser tab.';
      final first = ThoughtCondenser.extractNextBeat(raw);
      expect(first.beat, isNotNull);
      expect(first.beat, contains('Inspecting Active Window'));
      expect(first.beat, isNot(contains('**')));
      expect(first.beat, isNot(contains('window_id')));
    });

    test('publishes streaming deltas and throttles spokenBeatStream', () async {
      final bus = AgentThoughtBus(
        spokenBeatCooldown: const Duration(milliseconds: 500),
      );
      final allEvents = <AgentThoughtEvent>[];
      final spokenBeats = <AgentThoughtEvent>[];

      final sub1 = bus.stream.listen(allEvents.add);
      final sub2 = bus.spokenBeatStream.listen(spokenBeats.add);

      final session = bus.startSession(
        agentId: 'cua_agent',
        agentRole: 'Computer Use',
        model: 'meta/llama-3.3-70b-instruct',
        phase: AgentThoughtPhase.computerUse,
      );
      session.addDelta('**Checking Firefox** Reading the active tab title.\n');
      session.addDelta('Comparing flight prices across open tabs.\n');
      session.complete();

      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(allEvents.length, greaterThanOrEqualTo(2));
      // Second beat arrived within 500ms cooldown, so only 1 spoken beat fires!
      expect(spokenBeats, hasLength(1));
      expect(spokenBeats.first.spokenBeat, contains('Checking Firefox'));

      await sub1.cancel();
      await sub2.cancel();
      bus.dispose();
    });
  });

  group('LlmClient SSE Streaming Tests', () {
    test(
        'streamGenerateContent parses OpenAI SSE textDelta and tool_call chunks',
        () async {
      final sseFrames = <String>[
        'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'Checking '}
                }
              ]
            })}',
        '',
        'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'storage first.'}
                }
              ]
            })}',
        'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'call_1',
                        'function': {
                          'name': 'remember',
                          'arguments': '{"key":"ui_theme","value":"dark"}',
                        },
                      }
                    ]
                  }
                }
              ]
            })}',
        'data: [DONE]',
      ];

      final sseHttp = _SseMockHttpClient(sseFrames);
      final client = LlmClient(
        apiKey: 'test_key',
        baseUrl: 'https://integrate.api.nvidia.com/v1',
        model: 'meta/llama-3.3-70b-instruct',
      );

      final texts = <String>[];
      final calls = <Map<String, dynamic>>[];
      await for (final chunk in client.streamGenerateContent(
        prompt: 'Check disk space and remember my theme',
        modelOverride: 'meta/llama-3.3-70b-instruct',
        thinkingLevel: 'high',
        toolDeclarations: const [
          {
            'name': 'remember',
            'description': 'Store a key/value memory',
            'parameters': {
              'type': 'object',
              'properties': {
                'key': {'type': 'string'},
                'value': {'type': 'string'},
              },
            },
          },
        ],
        httpClient: sseHttp,
      )) {
        if (chunk.textDelta != null) texts.add(chunk.textDelta!);
        if (chunk.functionCall != null) calls.add(chunk.functionCall!);
      }

      expect(
        sseHttp.requestedUri.toString(),
        endsWith('/chat/completions'),
      );
      expect(sseHttp.requestedBody!['model'],
          equals('meta/llama-3.3-70b-instruct'));
      expect(sseHttp.requestedBody!['stream'], isTrue);
      expect(sseHttp.requestedBody!.containsKey('tools'), isTrue);
      expect(texts.join(), equals('Checking storage first.'));
      expect(calls, hasLength(1));
      expect(calls.single['tool'], equals('remember'));
      expect(
        calls.single['args'],
        equals({'key': 'ui_theme', 'value': 'dark'}),
      );
    });
  });

  group('CloudInferenceAgent Streaming CoT & UI Widget Tests', () {
    late LocalDatabase db;
    late Directory tempDir;
    late ToolDispatcher dispatcher;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('streaming_cot_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      dispatcher = ToolDispatcher(db: db, guard: SensitiveAppGuard());
    });

    tearDown(() async {
      db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'streamPrompt streams CoT to bus while MemoryExtractor is silent',
      () async {
        final bus = AgentThoughtBus(spokenBeatCooldown: Duration.zero);
        final busEvents = <AgentThoughtEvent>[];
        final sub = bus.stream.listen(busEvents.add);

        final provider = _StreamingThinkingProvider();
        final agent = CloudInferenceAgent(
          dispatcher: dispatcher,
          database: db,
          thoughtBus: bus,
          customProviderOverride: provider,
        );
        await agent.initialize();

        final streamEvents = <InferenceStreamEvent>[];
        await for (final ev in agent.streamPrompt(
          prompt: 'Inspect my open desktop windows',
          thinkingLevel: 'high',
          agentRole: 'Computer Use',
        )) {
          streamEvents.add(ev);
        }

        expect(provider.lastEnableThinking, isTrue);
        expect(
          streamEvents.any((e) => (e.thoughtDelta ?? '').isNotEmpty),
          isTrue,
        );
        final finalRes = streamEvents.last.finalResult!;
        expect(finalRes.thinking, contains('Inspecting Window State'));
        expect(finalRes.output, equals('Here is your window summary.'));
        expect(busEvents, isNotEmpty);

        // MemoryExtractor uses silentThoughts: true -> zero bus events emitted!
        busEvents.clear();
        final extractor = MemoryExtractor(dartanticAgent: agent);
        await extractor.extractMemories(
          userMessage: 'I am building a streaming cloud inference agent.',
          assistantReply: 'Awesome.',
        );
        expect(busEvents, isEmpty);

        await sub.cancel();
        bus.dispose();
      },
    );

    testWidgets('AgentThoughtCollapsible expands and collapses CoT in ChatTab',
        (tester) async {
      final msg = ui.ChatMessage(
        id: 'cot_1',
        isUser: false,
        text: 'Firefox and VS Code are open.',
        thinking: 'Checked AT-SPI window list and filtered hidden panels.',
        modelUsed: 'meta/llama-3.3-70b-instruct',
        timestamp: DateTime.now(),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ZenTheme.light(),
          home: Scaffold(
            body: ui.ChatTab(
              messages: [msg],
              onSendMessage: (_) async {},
            ),
          ),
        ),
      );

      expect(
        find.text('Thought process · meta/llama-3.3-70b-instruct'),
        findsOneWidget,
      );
      expect(
        find.text('Checked AT-SPI window list and filtered hidden panels.'),
        findsNothing,
      );

      await tester
          .tap(find.text('Thought process · meta/llama-3.3-70b-instruct'));
      await tester.pumpAndSettle();

      expect(
        find.text('Checked AT-SPI window list and filtered hidden panels.'),
        findsOneWidget,
      );
    });
  });
}
