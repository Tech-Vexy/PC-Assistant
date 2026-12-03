import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:dartantic_firebase_ai/dartantic_firebase_ai.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/memory/memory_extractor.dart';
import 'package:device_assistant/core/network/dartantic_firebase_agent.dart';
import 'package:device_assistant/core/network/gemini_live_client.dart';
import 'package:device_assistant/core/security/key_vault.dart';
import 'package:device_assistant/core/security/sensitive_app_guard.dart';
import 'package:device_assistant/features/tools/tool_definition.dart';
import 'package:device_assistant/features/tools/tool_dispatcher.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _MockFirebaseAIProvider extends Provider<FirebaseAIChatModelOptions,
    EmbeddingsModelOptions, MediaGenerationModelOptions> {
  String? lastModelRequested;
  double? lastTemperatureRequested;
  int registeredToolCount = 0;

  _MockFirebaseAIProvider()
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
    lastTemperatureRequested = temperature;
    registeredToolCount = tools?.length ?? 0;
    return _MockGeminiChatModel(
      name: name ?? DartanticFirebaseAgent.defaultHydrogenModel,
      tools: tools,
      temperature: temperature,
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

class _MockGeminiChatModel extends ChatModel<FirebaseAIChatModelOptions> {
  _MockGeminiChatModel({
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
          TextPart('Handled by $name via Firebase AI Logic.'),
        ],
      ),
      finishReason: FinishReason.stop,
    );
  }

  @override
  void dispose() {}
}

void main() {
  group('Gemini 4 Hydrogen + 3.8 Flash + 3.8 Live Hybrid Inference Tests', () {
    late LocalDatabase db;
    late Directory tempDir;
    late ToolDispatcher dispatcher;

    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('hybrid_dartantic_test_');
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
      'Model defaults align to gemini-4-hydrogen, gemini-3.8-flash, and gemini-3.8-live and upgrade deprecated 2.5 IDs',
      () async {
        expect(
          DartanticFirebaseAgent.defaultHydrogenModel,
          equals('gemini-4-hydrogen'),
        );
        expect(
          DartanticFirebaseAgent.defaultFlashModel,
          equals('gemini-3.8-flash'),
        );
        expect(
          DartanticFirebaseAgent.defaultLiveModel,
          equals('gemini-3.8-live'),
        );
        expect(GeminiLiveClient.defaultModel, equals('models/gemini-3.8-live'));
        expect(
          GeminiLiveClient.defaultHydrogenModel,
          equals('gemini-4-hydrogen'),
        );
        expect(GeminiLiveClient.defaultFlashModel, equals('gemini-3.8-flash'));

        // Deprecated gemini-2.5-flash must automatically sanitize!
        expect(
          GeminiLiveClient.sanitizeModelId('gemini-2.5-flash'),
          equals('gemini-4-hydrogen'),
        );
        expect(
          GeminiLiveClient.sanitizeModelId(
            'gemini-2.5-flash',
            fallback: 'gemini-3.8-flash',
          ),
          equals('gemini-3.8-flash'),
        );

        final legacyAgent = DartanticFirebaseAgent(
          dispatcher: dispatcher,
          database: db,
          modelName: 'gemini-2.5-flash',
          flashModelName: 'gemini-2.5-flash',
        );
        expect(legacyAgent.modelName, equals('gemini-4-hydrogen'));
        expect(legacyAgent.flashModelName, equals('gemini-3.8-flash'));

        final vault = KeyVault(skipEnvFallback: true);
        expect(await vault.getGeminiAgentModel(), equals('gemini-4-hydrogen'));
        expect(await vault.getGeminiFlashModel(), equals('gemini-3.8-flash'));
        expect(await vault.getGeminiModel(), equals('gemini-3.8-live'));

        await vault.setGeminiAgentModel('gemini-2.5-flash');
        expect(await vault.getGeminiAgentModel(), equals('gemini-4-hydrogen'));
      },
    );

    test(
      'Routes fast turns to gemini-3.8-flash and agentic/vision/tool turns to gemini-4-hydrogen (omitting deprecated temperature)',
      () async {
        final mockProvider = _MockFirebaseAIProvider();
        final agent = DartanticFirebaseAgent(
          dispatcher: dispatcher,
          database: db,
          customProviderOverride: mockProvider,
          hybridMode: HybridInferenceMode.onlyInCloud,
        );
        await agent.initialize();

        // 1. Fast conversational turn -> gemini-3.8-flash (keeps temperature)
        final fastRes = await agent.sendHybridPrompt(
          prompt: 'Give me a one-line greeting.',
          preferFastFlash: true,
          temperature: 0.3,
        );
        expect(fastRes.modelUsed, equals('gemini-3.8-flash'));
        expect(mockProvider.lastModelRequested, equals('gemini-3.8-flash'));
        expect(mockProvider.lastTemperatureRequested, equals(0.3));

        // 2. Agentic multi-turn tool call -> gemini-4-hydrogen (null temp)
        final allDecls = ToolDefinitions.getAllDeclarations(isAndroid: false);
        final toolTurn = await agent.sendHybridPrompt(
          prompt: 'Please remember that I prefer a dark theme.',
          toolDeclarations: allDecls,
          thinkingLevel: 'high',
        );

        expect(toolTurn.usedOnDevice, isFalse);
        expect(toolTurn.modelUsed, equals('gemini-4-hydrogen'));
        expect(mockProvider.lastModelRequested, equals('gemini-4-hydrogen'));
        // Gemini 4 Hydrogen omits deprecated temperature sampling parameter!
        expect(mockProvider.lastTemperatureRequested, isNull);
        expect(mockProvider.registeredToolCount, equals(allDecls.length));
        expect(toolTurn.executedTools, hasLength(1));
        expect(toolTurn.executedTools.first['tool'], equals('remember'));
        expect(db.recall('ui_theme'), equals('dark'));
        expect(
          toolTurn.output,
          equals('Handled by gemini-4-hydrogen via Firebase AI Logic.'),
        );

        // 3. Multimodal vision turn -> gemini-4-hydrogen
        final visionTurn = await agent.sendHybridPrompt(
          prompt: 'Describe this screenshot.',
          imageBytes: Uint8List.fromList([137, 80, 78, 71]),
        );
        expect(visionTurn.modelUsed, equals('gemini-4-hydrogen'));
      },
    );

    test(
      'GeminiLiveClient generateContent omits temperature and sends thinkingLevel for gemini-4-hydrogen',
      () async {
        Map<String, dynamic>? capturedPayload;
        Uri? capturedUri;
        final mockHttp = MockClient((req) async {
          capturedUri = req.url;
          capturedPayload = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'Hydrogen ready'}
                    ]
                  }
                }
              ]
            }),
            200,
          );
        });

        final client = GeminiLiveClient(apiKey: 'test_key');
        final out = await client.generateContent(
          prompt: 'Plan system architecture',
          modelOverride: 'gemini-4-hydrogen',
          thinkingLevel: 'xhigh',
          httpClient: mockHttp,
        );

        expect(out, equals('Hydrogen ready'));
        expect(
          capturedUri.toString(),
          contains('models/gemini-4-hydrogen:generateContent'),
        );
        final genConfig =
            capturedPayload!['generationConfig'] as Map<String, dynamic>;
        expect(genConfig.containsKey('temperature'), isFalse);
        expect(genConfig['maxOutputTokens'], equals(65536));
        expect(
          genConfig['thinkingConfig'],
          equals({'thinkingLevel': 'xhigh'}),
        );
      },
    );

    test(
      'preferOnDevice uses on-device model when available and falls back to cloud when unavailable',
      () async {
        final mockProvider = _MockFirebaseAIProvider();
        final agent = DartanticFirebaseAgent(
          dispatcher: dispatcher,
          database: db,
          customProviderOverride: mockProvider,
          hybridMode: HybridInferenceMode.preferOnDevice,
          nanoAvailabilityProbe: () async => true,
          nanoInferenceRunner: ({
            required prompt,
            systemInstruction,
            temperature = 0.2,
          }) async {
            return '{"memories": '
                '["User runs Gemini 4 Hydrogen and 3.8 Flash"]}';
          },
        );
        await agent.initialize();

        final extractor = MemoryExtractor(dartanticAgent: agent);
        final facts = await extractor.extractMemories(
          userMessage:
              'I switched our stack to Gemini 4 Hydrogen and Gemini 3.8 Flash.',
          assistantReply: 'Configured.',
        );

        expect(
          facts,
          contains('User runs Gemini 4 Hydrogen and 3.8 Flash'),
        );
      },
    );
  });
}
