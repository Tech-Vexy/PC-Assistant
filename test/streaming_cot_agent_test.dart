import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:dartantic_firebase_ai/dartantic_firebase_ai.dart';
import 'package:device_assistant/core/agent/agent_thought_bus.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/memory/memory_extractor.dart';
import 'package:device_assistant/core/network/dartantic_firebase_agent.dart';
import 'package:device_assistant/core/network/gemini_live_client.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_definition.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';
import 'package:device_assistant/features/ui/screens/chat_tab.dart' as ui;
import 'package:device_assistant/features/ui/theme/zen_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _TestWsSink implements WebSocketSink {
  final StreamSink<dynamic> _inner;
  _TestWsSink(this._inner);

  @override
  void add(dynamic data) => _inner.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<dynamic> stream) => _inner.addStream(stream);

  @override
  Future<void> close([int? closeCode, String? closeReason]) => _inner.close();

  @override
  Future<void> get done => _inner.done;
}

class _TestWebSocketChannel extends StreamChannelMixin<dynamic>
    implements WebSocketChannel {
  final serverToClient = StreamController<dynamic>.broadcast();
  final clientToServer = StreamController<dynamic>.broadcast();

  @override
  Stream<dynamic> get stream => serverToClient.stream;

  @override
  WebSocketSink get sink => _TestWsSink(clientToServer.sink);

  @override
  String? get closeReason => null;

  @override
  int? get closeCode => null;

  @override
  String? get protocol => null;

  @override
  Future<void> get ready => Future.value();

  void dispose() {
    serverToClient.close();
    clientToServer.close();
  }
}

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

class _StreamingThinkingProvider extends Provider<FirebaseAIChatModelOptions,
    EmbeddingsModelOptions, MediaGenerationModelOptions> {
  bool lastEnableThinking = false;

  _StreamingThinkingProvider()
      : super(
          name: 'streaming_thinking_mock',
          displayName: 'Streaming Thinking Mock',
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
    lastEnableThinking = enableThinking;
    return _StreamingThinkingChatModel(
      name: name ?? DartanticFirebaseAgent.defaultHydrogenModel,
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

class _StreamingThinkingChatModel
    extends ChatModel<FirebaseAIChatModelOptions> {
  _StreamingThinkingChatModel({
    required super.name,
    super.tools,
    super.temperature,
  }) : super(defaultOptions: const FirebaseAIChatModelOptions());

  @override
  Stream<ChatResult<ChatMessage>> sendStream(
    List<ChatMessage> messages, {
    FirebaseAIChatModelOptions? options,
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
        agentId: 'cua_hydrogen',
        agentRole: 'Computer Use',
        model: 'gemini-4-hydrogen',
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

  group('GeminiLiveClient Non-Blocking Tools, CoT & SSE Streaming Tests', () {
    test(
        'marks CUA & reasoning tools NON_BLOCKING, streams Live thoughts, '
        'and narrates background CoT when idle', () async {
      final ws = _TestWebSocketChannel();
      final sentPayloads = <Map<String, dynamic>>[];
      ws.clientToServer.stream.listen((raw) {
        sentPayloads.add(jsonDecode(raw as String) as Map<String, dynamic>);
      });

      final bus = AgentThoughtBus(spokenBeatCooldown: Duration.zero);
      final decls = ToolDefinitions.getAllDeclarations(isAndroid: false);
      final client = GeminiLiveClient(
        apiKey: 'test_key',
        toolDeclarations: decls,
        thoughtBus: bus,
        channelFactory: (_) => ws,
      );

      final connectFuture = client.connect();
      ws.serverToClient.add(jsonEncode({'setupComplete': {}}));
      await connectFuture;

      // 1. Setup frame marks CUA/planning/reason_and_act NON_BLOCKING
      final setupFrame = sentPayloads.first['setup'] as Map<String, dynamic>;
      final toolsList = setupFrame['tools'] as List<dynamic>;
      final fnDecls = (toolsList.first['functionDeclarations'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final reasonDecl =
          fnDecls.firstWhere((d) => d['name'] == 'reason_and_act');
      final rememberDecl = fnDecls.firstWhere((d) => d['name'] == 'remember');
      expect(reasonDecl['behavior'], equals('NON_BLOCKING'));
      expect(rememberDecl.containsKey('behavior'), isFalse);

      // 2. Live modelTurn thought: true emits on thoughtStream + bus
      final liveThoughts = <String>[];
      client.thoughtStream.listen(liveThoughts.add);

      ws.serverToClient.add(
        jsonEncode({
          'serverContent': {
            'modelTurn': {
              'parts': [
                {
                  'thought': true,
                  'text': 'Considering whether to delegate to Hydrogen.',
                },
                {'text': 'Let me check that on your desktop.'},
              ],
            },
            'turnComplete': true,
          },
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        liveThoughts,
        contains('Considering whether to delegate to Hydrogen.'),
      );
      expect(client.isIdleForNarration, isTrue);

      // 3. NON_BLOCKING tool call keeps Live idle for CoT narration
      GeminiToolCallEvent? toolEvt;
      client.toolCallStream.listen((e) => toolEvt = e);
      ws.serverToClient.add(
        jsonEncode({
          'toolCall': {
            'functionCalls': [
              {
                'id': 'nb_1',
                'name': 'reason_and_act',
                'args': {'goal': 'Summarize open browser windows'},
              },
            ],
          },
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(toolEvt, isNotNull);
      expect(toolEvt!.isNonBlocking, isTrue);
      expect(client.isIdleForNarration, isTrue);

      // Narrate Hydrogen's thought while NON_BLOCKING tool runs!
      final narrated = client.sendThoughtNarration(
        agentRole: 'Computer Use',
        spokenBeat: 'Inspecting open Firefox and VS Code windows now.',
      );
      expect(narrated, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        jsonEncode(sentPayloads.last),
        contains('Inspecting open Firefox and VS Code windows now.'),
      );

      // Return toolResponse -> automatically uses WHEN_IDLE scheduling
      client.sendToolResponse(
        callId: 'nb_1',
        name: 'reason_and_act',
        result: {'status': 'done', 'output': '2 windows open'},
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final toolRespFrame = sentPayloads.last['toolResponse'] as Map;
      final fnResp = (toolRespFrame['functionResponses'] as List).first as Map;
      expect((fnResp['response'] as Map)['scheduling'], equals('WHEN_IDLE'));

      client.dispose();
      ws.dispose();
      bus.dispose();
    });

    test('streamGenerateContent parses SSE thoughtDelta and textDelta chunks',
        () async {
      final sseFrames = <String>[
        'data: ${jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'thought': true,
                        'text': '**Planning Steps**\nChecking storage first.',
                      }
                    ]
                  }
                }
              ]
            })}',
        '',
        'data: ${jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'You have 60 GB '}
                    ]
                  }
                }
              ]
            })}',
        'data: ${jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'free on disk.'}
                    ]
                  }
                }
              ]
            })}',
        'data: [DONE]',
      ];

      final sseHttp = _SseMockHttpClient(sseFrames);
      final client = GeminiLiveClient(apiKey: 'test_key');

      final thoughts = <String>[];
      final texts = <String>[];
      await for (final chunk in client.streamGenerateContent(
        prompt: 'Check disk space',
        modelOverride: 'gemini-4-hydrogen',
        thinkingLevel: 'high',
        httpClient: sseHttp,
      )) {
        if (chunk.thoughtDelta != null) thoughts.add(chunk.thoughtDelta!);
        if (chunk.textDelta != null) texts.add(chunk.textDelta!);
      }

      expect(
        sseHttp.requestedUri.toString(),
        contains('models/gemini-4-hydrogen:streamGenerateContent'),
      );
      expect(sseHttp.requestedUri.toString(), contains('alt=sse'));
      final genCfg =
          sseHttp.requestedBody!['generationConfig'] as Map<String, dynamic>;
      expect(
        genCfg['thinkingConfig'],
        equals({'thinkingLevel': 'high', 'includeThoughts': true}),
      );
      expect(thoughts.join(), contains('Planning Steps'));
      expect(texts.join(), equals('You have 60 GB free on disk.'));
      client.dispose();
    });
  });

  group('DartanticFirebaseAgent Streaming CoT & UI Widget Tests', () {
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
      'streamHybridPrompt streams CoT to bus while MemoryExtractor is silent',
      () async {
        final bus = AgentThoughtBus(spokenBeatCooldown: Duration.zero);
        final busEvents = <AgentThoughtEvent>[];
        final sub = bus.stream.listen(busEvents.add);

        final provider = _StreamingThinkingProvider();
        final agent = DartanticFirebaseAgent(
          dispatcher: dispatcher,
          database: db,
          thoughtBus: bus,
          customProviderOverride: provider,
          hybridMode: HybridInferenceMode.onlyInCloud,
        );
        await agent.initialize();

        final streamEvents = <HybridStreamEvent>[];
        await for (final ev in agent.streamHybridPrompt(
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
          userMessage: 'I am building a streaming Gemini 4 Hydrogen agent.',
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
        modelUsed: 'gemini-4-hydrogen',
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
        find.text('Thought process · gemini-4-hydrogen'),
        findsOneWidget,
      );
      expect(
        find.text('Checked AT-SPI window list and filtered hidden panels.'),
        findsNothing,
      );

      await tester.tap(find.text('Thought process · gemini-4-hydrogen'));
      await tester.pumpAndSettle();

      expect(
        find.text('Checked AT-SPI window list and filtered hidden panels.'),
        findsOneWidget,
      );
    });
  });
}
