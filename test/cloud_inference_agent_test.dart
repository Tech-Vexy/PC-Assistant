import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/memory/memory_extractor.dart';
import 'package:device_assistant/core/network/cloud_inference_agent.dart';
import 'package:device_assistant/core/network/llm_client.dart';
import 'package:device_assistant/core/security/key_vault.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_definition.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _MockNimProvider extends Provider<OpenAIChatOptions,
    EmbeddingsModelOptions, MediaGenerationModelOptions> {
  String? lastModelRequested;
  double? lastTemperatureRequested;
  bool? lastThinkingRequested;
  int registeredToolCount = 0;
  String? mockResponse;

  _MockNimProvider()
      : super(
          name: 'nvidia_nim',
          displayName: 'Mock NVIDIA NIM',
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
    lastModelRequested = name;
    lastTemperatureRequested = temperature;
    lastThinkingRequested = enableThinking;
    registeredToolCount = tools?.length ?? 0;
    return _MockChatModel(
      name: name ?? CloudInferenceAgent.defaultPrimaryModel,
      tools: tools,
      temperature: temperature,
      forcedResponse: mockResponse,
    );
  }

  @override
  EmbeddingsModel<EmbeddingsModelOptions> createEmbeddingsModel({
    String? name,
    EmbeddingsModelOptions? options,
  }) {
    throw UnimplementedError();
  }

  @override
  MediaGenerationModel<MediaGenerationModelOptions> createMediaModel({
    String? name,
    List<Tool>? tools,
    MediaGenerationModelOptions? options,
  }) {
    throw UnimplementedError();
  }
}

class _MockChatModel extends ChatModel<OpenAIChatOptions> {
  final String? forcedResponse;

  _MockChatModel({
    required super.name,
    super.tools,
    super.temperature,
    this.forcedResponse,
  }) : super(defaultOptions: const OpenAIChatOptions());

  @override
  Stream<ChatResult<ChatMessage>> sendStream(
    List<ChatMessage> messages, {
    OpenAIChatOptions? options,
    Schema? outputSchema,
  }) async* {
    final hasToolResult = messages.any(
      (m) => m.parts.whereType<ToolPart>().any(
            (p) => p.kind == ToolPartKind.result,
          ),
    );

    if (!hasToolResult && (tools?.isNotEmpty ?? false)) {
      final lastText = messages.last.parts.text.toLowerCase();
      if (lastText.contains('remember') || lastText.contains('dark theme')) {
        yield ChatResult<ChatMessage>(
          output: ChatMessage(
            role: ChatMessageRole.model,
            parts: [
              ToolPart.call(
                callId: 'call_1',
                toolName: 'remember',
                arguments: const {
                  'key': 'ui_theme',
                  'value': 'dark',
                  'category': 'preference',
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
        parts: [
          TextPart(forcedResponse ?? 'Handled by $name.'),
        ],
      ),
      finishReason: FinishReason.stop,
    );
  }

  @override
  void dispose() {}
}

class _FailingProvider extends Provider<OpenAIChatOptions,
    EmbeddingsModelOptions, MediaGenerationModelOptions> {
  _FailingProvider()
      : super(
          name: 'failing_mock',
          displayName: 'Failing Mock',
          defaultModelNames: const {ModelKind.chat: 'fail-model'},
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
  }) =>
      _FailingChatModel(name: name ?? 'fail-model');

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

class _FailingChatModel extends ChatModel<OpenAIChatOptions> {
  _FailingChatModel({required super.name})
      : super(defaultOptions: const OpenAIChatOptions());

  @override
  Stream<ChatResult<ChatMessage>> sendStream(
    List<ChatMessage> messages, {
    OpenAIChatOptions? options,
    Schema? outputSchema,
  }) =>
      Stream.error(StateError('simulated provider failure'));

  @override
  void dispose() {}
}

void main() {
  group('NVIDIA NIM Cloud Inference Tests', () {
    late LocalDatabase db;
    late Directory tempDir;
    late ToolDispatcher dispatcher;

    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      tempDir =
          await Directory.systemTemp.createTemp('cloud_inference_agent_test_');
      db = LocalDatabase();
      await db.initialize(baseDirectory: tempDir);
      dispatcher = ToolDispatcher(
        db: db,
        guard: SensitiveAppGuard(),
      );
    });

    tearDown(() async {
      db.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'Model defaults align to NVIDIA NIM and legacy gemini-* overrides resolve to the configured model',
      () async {
        expect(
          CloudInferenceAgent.defaultPrimaryModel,
          equals('nvidia/nemotron-3-ultra-550b-a55b'),
        );
        expect(
          CloudInferenceAgent.defaultFastModel,
          equals('z-ai/glm-5.3-flash'),
        );

        final llm = LlmClient(
          apiKey: 'test_key',
          baseUrl: 'https://integrate.api.nvidia.com/v1',
          model: CloudInferenceAgent.defaultPrimaryModel,
          fastModel: 'qwen/qwen3-32b',
        );
        // Legacy gemini-* ids (bare or models/-prefixed) map to the
        // configured NIM model; explicit provider ids pass through.
        expect(
          llm.resolveModel('gemini-2.5-flash'),
          equals('nvidia/nemotron-3-ultra-550b-a55b'),
        );
        expect(
          llm.resolveModel('models/gemini-4-hydrogen'),
          equals('nvidia/nemotron-3-ultra-550b-a55b'),
        );
        expect(llm.resolveModel(null),
            equals('nvidia/nemotron-3-ultra-550b-a55b'));
        expect(llm.resolveModel('qwen/qwen3-32b'), equals('qwen/qwen3-32b'));
        expect(
          llm.resolveModel('models/qwen/qwen3-32b'),
          equals('qwen/qwen3-32b'),
        );

        final nimAgent = CloudInferenceAgent(
          dispatcher: dispatcher,
          database: db,
          llmClient: llm,
        );
        expect(nimAgent.modelName, equals('nvidia/nemotron-3-ultra-550b-a55b'));
        expect(nimAgent.flashModelName, equals('qwen/qwen3-32b'));

        final vault = KeyVault(skipEnvFallback: true);
        await vault.setNvidiaNimModel('qwen/qwen2.5-72b-instruct');
        expect(
          await vault.getNvidiaNimModel(),
          equals('qwen/qwen2.5-72b-instruct'),
        );
      },
    );

    test(
      'Routes fast turns to the flash model and agentic/vision/tool turns to the primary model',
      () async {
        const primary = 'nvidia/nemotron-3-ultra-550b-a55b';
        const flash = 'qwen/qwen3-32b';
        final mockProvider = _MockNimProvider();
        final agent = CloudInferenceAgent(
          dispatcher: dispatcher,
          database: db,
          customProviderOverride: mockProvider,
          modelName: primary,
          flashModelName: flash,
        );
        await agent.initialize();

        // 1. Fast conversational turn -> flash model (keeps temperature)
        final fastRes = await agent.sendPromptResult(
          prompt: 'Give me a one-line greeting.',
          preferFastFlash: true,
          temperature: 0.3,
        );
        expect(fastRes.modelUsed, equals(flash));
        expect(mockProvider.lastModelRequested, equals(flash));
        expect(mockProvider.lastTemperatureRequested, equals(0.3));

        // 2. Agentic multi-turn tool call -> primary model
        final allDecls = ToolDefinitions.getAllDeclarations(isAndroid: false);
        final toolTurn = await agent.sendPromptResult(
          prompt: 'Please remember that I prefer a dark theme.',
          toolDeclarations: allDecls,
          thinkingLevel: 'high',
        );

        expect(toolTurn.modelUsed, equals(primary));
        expect(mockProvider.lastModelRequested, equals(primary));
        expect(mockProvider.lastThinkingRequested, isFalse);
        expect(mockProvider.registeredToolCount, equals(allDecls.length));
        expect(toolTurn.executedTools, hasLength(1));
        expect(toolTurn.executedTools.first['tool'], equals('remember'));
        expect(db.recall('ui_theme'), equals('dark'));
        expect(toolTurn.output, equals('Handled by $primary.'));

        final scopedAgent = await agent.buildScopedAgent(
          role: 'NIM sub-agent',
          allowedToolNames: const [],
          targetModel: primary,
          onBuildToolLog: () => [],
          enableThinking: true,
        );
        await scopedAgent.send('Reply briefly.');
        expect(mockProvider.lastThinkingRequested, isFalse);

        // 3. Multimodal vision turn -> primary model
        final visionTurn = await agent.sendPromptResult(
          prompt: 'Describe this screenshot.',
          imageBytes: Uint8List.fromList([137, 80, 78, 71]),
        );
        expect(visionTurn.modelUsed, equals(primary));
      },
    );

    test(
      'LlmClient generateContent posts OpenAI chat completions and resolves legacy model ids',
      () async {
        Map<String, dynamic>? capturedPayload;
        Uri? capturedUri;
        final mockHttp = MockClient((req) async {
          capturedUri = req.url;
          capturedPayload = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'role': 'assistant',
                    'content': 'NIM ready',
                  }
                }
              ]
            }),
            200,
          );
        });

        final client = LlmClient(
          apiKey: 'test_key',
          baseUrl: 'https://integrate.api.nvidia.com/v1',
          model: 'nvidia/nemotron-3-ultra-550b-a55b',
        );
        final out = await client.generateContent(
          prompt: 'Plan system architecture',
          modelOverride: 'gemini-4-hydrogen',
          thinkingLevel: 'xhigh',
          httpClient: mockHttp,
        );

        expect(out, equals('NIM ready'));
        expect(capturedUri.toString(), endsWith('/chat/completions'));
        expect(
          capturedPayload!['model'],
          equals('nvidia/nemotron-3-ultra-550b-a55b'),
        );
        expect(capturedPayload!['temperature'], equals(0.7));
        expect(capturedPayload!['stream'], isFalse);
        final messages = capturedPayload!['messages'] as List<dynamic>;
        expect(messages.single['role'], equals('user'));
      },
    );

    test(
      'MemoryExtractor distills facts silently through the cloud provider',
      () async {
        final mockProvider = _MockNimProvider()
          ..mockResponse = '{"memories": '
              '["User runs NVIDIA NIM llama-3.3-70b"]}';
        final agent = CloudInferenceAgent(
          dispatcher: dispatcher,
          database: db,
          customProviderOverride: mockProvider,
        );
        await agent.initialize();

        final extractor = MemoryExtractor(dartanticAgent: agent);
        final facts = await extractor.extractMemories(
          userMessage: 'I switched our stack to NVIDIA NIM llama-3.3-70b.',
          assistantReply: 'Configured.',
        );

        expect(
          facts.map((f) => f.text),
          contains('User runs NVIDIA NIM llama-3.3-70b'),
        );
      },
    );

    test(
      'Cloud failure surfaces an error event and result instead of silence',
      () async {
        // Provider that throws on every request.
        final failing = _FailingProvider();
        final agent = CloudInferenceAgent(
          dispatcher: dispatcher,
          database: db,
          customProviderOverride: failing,
        );
        await agent.initialize();

        final events = <InferenceStreamEvent>[];
        await for (final ev in agent.streamPrompt(
          prompt: 'Say hello',
          agentRole: 'Zen',
        )) {
          events.add(ev);
        }

        expect(events.any((e) => e.error != null), isTrue);
        final res = events.last.finalResult!;
        expect(res.output, startsWith('Error:'));
        expect(res.providerUsed, equals('cloud_error'));
      },
    );
  });
}
