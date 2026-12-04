import 'dart:async';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:dartantic_firebase_ai/dartantic_firebase_ai.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../../features/tools/tool_definition.dart';
import '../../features/tools/tool_dispatcher.dart';
import '../../platform/android/android_bridge.dart';
import '../agent/agent_thought_bus.dart';
import '../database/local_database.dart';
import '../inference/litert_function_gemma_engine.dart';
import 'gemini_live_client.dart';

/// Hybrid routing policy between on-device models and cloud Gemini 4 / 3.8.
enum HybridInferenceMode {
  /// Prefer on-device model when available and suitable, automatically
  /// escalating to `gemini-3.8-flash` or `gemini-4-hydrogen` in the cloud.
  preferOnDevice('prefer_on_device'),

  /// Prefer cloud (`gemini-4-hydrogen` / `gemini-3.8-flash`), falling back to
  /// on-device inference when offline or cloud inference fails.
  preferInCloud('prefer_in_cloud'),

  /// Strictly run on-device (no cloud calls).
  onlyOnDevice('only_on_device'),

  /// Strictly run in cloud (`gemini-4-hydrogen` / `gemini-3.8-flash`).
  onlyInCloud('only_in_cloud');

  final String storageValue;
  const HybridInferenceMode(this.storageValue);

  static HybridInferenceMode fromStorage(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'prefer_in_cloud':
        return HybridInferenceMode.preferInCloud;
      case 'only_on_device':
        return HybridInferenceMode.onlyOnDevice;
      case 'only_in_cloud':
        return HybridInferenceMode.onlyInCloud;
      case 'prefer_on_device':
      default:
        return HybridInferenceMode.preferOnDevice;
    }
  }
}

/// Structured telemetry and output from a Hybrid Inference turn.
class HybridInferenceResult {
  final String output;
  final String thinking;
  final String modelUsed;
  final String providerUsed;
  final bool usedOnDevice;
  final List<Map<String, dynamic>> executedTools;

  const HybridInferenceResult({
    required this.output,
    this.thinking = '',
    required this.modelUsed,
    required this.providerUsed,
    required this.usedOnDevice,
    this.executedTools = const [],
  });
}

/// Incremental event yielded by [DartanticFirebaseAgent.streamHybridPrompt].
class HybridStreamEvent {
  final String? thoughtDelta;
  final String? textDelta;
  final Map<String, dynamic>? toolExecuted;
  final HybridInferenceResult? finalResult;
  final String modelUsed;
  final String agentRole;

  const HybridStreamEvent({
    this.thoughtDelta,
    this.textDelta,
    this.toolExecuted,
    this.finalResult,
    required this.modelUsed,
    this.agentRole = 'Zen',
  });
}

/// Adapter interface abstracting Dartantic + Firebase AI Logic Hybrid Agent.
abstract class GeminiAgentEngine {
  Future<String> sendPrompt({
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
  });

  Future<void> initialize();
  bool get isReady;
}

/// Dartantic + Firebase AI Logic Streaming Hybrid Agent implementation.
///
/// Orchestrates real-time streaming & Chain-of-Thought across:
/// 1. **On-device tier** (Gemini Nano / local SLM when available).
/// 2. **Gemini 4 Hydrogen (`gemini-4-hydrogen`)**: Primary Computer Use,
///    multimodal vision, multi-step reasoning, and function-calling engine.
/// 3. **Gemini 3.8 Flash (`gemini-3.8-flash`)**: High-speed streaming reasoning
///    & Computer Use failover tier.
/// 4. **Gemini 3.8 Live (`gemini-3.8-live`)**: Bidirectional voice interaction
///    and asynchronous function-calling companion via [GeminiLiveClient].
class DartanticFirebaseAgent implements GeminiAgentEngine {
  static const String geminiNanoModel = 'gemini-nano';
  static const String defaultHydrogenModel = 'gemini-4-hydrogen';
  static const String defaultFlashModel = 'gemini-3.8-flash';
  static const String defaultLiveModel = 'gemini-3.8-live';

  /// Evaluates prompt and context to determine whether a task requires deep
  /// multi-step reasoning (`gemini-4-hydrogen`) vs. fast Flash / on-device.
  static bool isComplexTask({
    required String taskDescription,
    int toolCount = 0,
    bool requiresMultiStep = false,
    bool hasVisualContext = false,
  }) {
    if (requiresMultiStep || hasVisualContext || toolCount > 4) {
      return true;
    }

    final lower = taskDescription.toLowerCase();
    const complexKeywords = [
      'plan',
      'decompose',
      'step by step',
      'workflow',
      'orchestrat',
      'strategy',
      'deep analysis',
      'coordinate',
      'multi-step',
      'sub-agent',
      'hierarchy',
      'inspect screen',
    ];

    return complexKeywords.any((kw) => lower.contains(kw));
  }

  final ToolDispatcher dispatcher;
  final LocalDatabase database;
  final String modelName;
  final String flashModelName;
  final bool useVertex;
  final HybridInferenceMode hybridMode;
  final GeminiLiveClient? geminiClient;
  final AndroidBridge? androidBridge;
  final LiteRtFunctionGemmaEngine liteRtEngine;
  final AgentThoughtBus thoughtBus;
  final Future<String?> Function()? apiKeyProvider;
  final Future<bool> Function()? nanoAvailabilityProbe;
  final Future<String?> Function({
    required String prompt,
    String? systemInstruction,
    double temperature,
  })? nanoInferenceRunner;
  final Provider? customProviderOverride;

  /// Optional BYOK provider (OpenRouter, NVIDIA NIM, ...) resolved from
  /// KeyVault via `ByokProviderCatalog`. When set, cloud calls route through
  /// this OpenAI-compatible provider instead of the Gemini cascade.
  final Provider? byokProvider;

  /// When true, [modelName]/[flashModelName] are treated as opaque provider
  /// model IDs and Gemini-specific sanitization/thinking normalization is
  /// skipped. Set together with [byokProvider].
  final bool bypassModelSanitization;

  bool _isReady = false;
  bool _isNanoAvailable = false;
  HybridInferenceResult? _lastResult;

  /// Registry of named MCP servers.
  ///
  /// Register servers with [registerMcpServer] so they can be referenced by
  /// name in [buildScopedAgent] (via [mcpServerNames]) and in `spawn_agent`
  /// tool calls (via the `mcp_servers` parameter).  Remote HTTP servers and
  /// local stdio servers are both supported via [McpClient].
  final Map<String, McpClient> _mcpRegistry = {};

  /// Registers a named MCP server so it can be granted to sub-agents.
  ///
  /// Pass a [McpClient.local] or [McpClient.remote] instance.
  /// If a server with the same [name] is already registered it is replaced
  /// (the old one is disposed first).
  void registerMcpServer(String name, McpClient client) {
    _mcpRegistry[name]?.dispose();
    _mcpRegistry[name] = client;
    debugPrint('[DartanticFirebaseAgent] MCP server registered: $name');
  }

  /// Removes and disposes a previously registered MCP server by [name].
  /// Returns `true` if the server was found and removed.
  bool unregisterMcpServer(String name) {
    final existing = _mcpRegistry.remove(name);
    existing?.dispose();
    if (existing != null) {
      debugPrint('[DartanticFirebaseAgent] MCP server unregistered: $name');
    }
    return existing != null;
  }

  /// Returns the names of all currently registered MCP servers.
  List<String> get registeredMcpServers => List.unmodifiable(_mcpRegistry.keys);

  DartanticFirebaseAgent({
    required this.dispatcher,
    required this.database,
    this.geminiClient,
    this.androidBridge,
    LiteRtFunctionGemmaEngine? liteRtEngine,
    AgentThoughtBus? thoughtBus,
    this.apiKeyProvider,
    this.nanoAvailabilityProbe,
    this.nanoInferenceRunner,
    this.customProviderOverride,
    this.byokProvider,
    this.bypassModelSanitization = false,
    String modelName = defaultHydrogenModel,
    String flashModelName = defaultFlashModel,
    this.useVertex = false,
    this.hybridMode = HybridInferenceMode.preferOnDevice,
  })  : liteRtEngine = liteRtEngine ?? LiteRtFunctionGemmaEngine(),
        thoughtBus = thoughtBus ?? AgentThoughtBus.instance,
        modelName = bypassModelSanitization
            ? modelName.trim()
            : GeminiLiveClient.sanitizeModelId(
                modelName,
                fallback: defaultHydrogenModel,
              ),
        flashModelName = bypassModelSanitization
            ? flashModelName.trim()
            : GeminiLiveClient.sanitizeModelId(
                flashModelName,
                fallback: defaultFlashModel,
              );

  @override
  bool get isReady => _isReady;

  /// True if the last hardware/AICore probe reported on-device Nano ready.
  bool get isGeminiNanoAvailable => _isNanoAvailable;

  /// Metadata from the most recent [sendHybridPrompt] / [streamHybridPrompt].
  HybridInferenceResult? get lastResult => _lastResult;

  @override
  Future<void> initialize() async {
    try {
      Agent.providerFactories['firebase-google'] = () => FirebaseAIProvider(
            backend: FirebaseAIBackend.googleAI,
          );
      Agent.providerFactories['firebase-vertex'] = () => FirebaseAIProvider(
            backend: FirebaseAIBackend.vertexAI,
          );
      _isNanoAvailable = await checkGeminiNanoAvailability();
      _isReady = true;
      debugPrint(
        '[DartanticFirebaseAgent] Ready — agent: $modelName, '
        'flash: $flashModelName (Vertex: $useVertex), '
        'hybrid: ${hybridMode.storageValue}, on-device: $_isNanoAvailable',
      );
    } catch (e) {
      debugPrint(
        '[DartanticFirebaseAgent] Init warning (fallback active): $e',
      );
      _isReady = false;
    }
  }

  /// Re-probes whether on-device Gemini Nano is currently available.
  Future<bool> checkGeminiNanoAvailability() async {
    try {
      if (nanoAvailabilityProbe != null) {
        _isNanoAvailable = await nanoAvailabilityProbe!();
        return _isNanoAvailable;
      }
      if (nanoInferenceRunner != null) {
        _isNanoAvailable = true;
        return true;
      }
      if (androidBridge != null) {
        _isNanoAvailable = await androidBridge!.isGeminiNanoAvailable();
        return _isNanoAvailable;
      }
    } catch (_) {}
    _isNanoAvailable = false;
    return false;
  }

  @override
  Future<String> sendPrompt({
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.4,
    String? thinkingLevel,
    String? responseMimeType,
    bool preferFastFlash = false,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    HybridInferenceMode? modeOverride,
    String agentId = 'zen_orchestrator',
    String agentRole = 'Zen',
    int agentDepth = 0,
    bool silentThoughts = false,
  }) async {
    final res = await sendHybridPrompt(
      prompt: prompt,
      systemPrompt: systemPrompt,
      toolDeclarations: toolDeclarations,
      temperature: temperature,
      thinkingLevel: thinkingLevel,
      responseMimeType: responseMimeType,
      preferFastFlash: preferFastFlash,
      imageBytes: imageBytes,
      imageMimeType: imageMimeType,
      modeOverride: modeOverride,
      agentId: agentId,
      agentRole: agentRole,
      agentDepth: agentDepth,
      silentThoughts: silentThoughts,
    );
    return res.output;
  }

  /// Executes a streaming turn and collects the final [HybridInferenceResult]
  /// while still publishing real-time CoT chunks onto [thoughtBus].
  Future<HybridInferenceResult> sendHybridPrompt({
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.4,
    String? thinkingLevel,
    String? responseMimeType,
    bool preferFastFlash = false,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    HybridInferenceMode? modeOverride,
    String agentId = 'zen_orchestrator',
    String agentRole = 'Zen',
    int agentDepth = 0,
    bool silentThoughts = false,
    bool isUiRecovery = false,
  }) async {
    HybridInferenceResult? completed;
    await for (final event in streamHybridPrompt(
      prompt: prompt,
      systemPrompt: systemPrompt,
      toolDeclarations: toolDeclarations,
      temperature: temperature,
      thinkingLevel: thinkingLevel,
      responseMimeType: responseMimeType,
      preferFastFlash: preferFastFlash,
      imageBytes: imageBytes,
      imageMimeType: imageMimeType,
      modeOverride: modeOverride,
      agentId: agentId,
      agentRole: agentRole,
      agentDepth: agentDepth,
      silentThoughts: silentThoughts,
      isUiRecovery: isUiRecovery,
    )) {
      if (event.finalResult != null) {
        completed = event.finalResult;
      }
    }
    final fallback = completed ??
        HybridInferenceResult(
          output: '',
          modelUsed: modelName,
          providerUsed: 'unconfigured',
          usedOnDevice: false,
        );
    _lastResult = fallback;
    return fallback;
  }

  /// Streams Chain-of-Thought (`thoughtDelta`), live tool executions
  /// (`toolExecuted`), incremental text (`textDelta`), and the completed
  /// [HybridInferenceResult] across `gemini-4-hydrogen`, `gemini-3.8-flash`,
  /// and on-device models.
  Stream<HybridStreamEvent> streamHybridPrompt({
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.4,
    String? thinkingLevel,
    String? responseMimeType,
    bool preferFastFlash = false,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    HybridInferenceMode? modeOverride,
    String agentId = 'zen_orchestrator',
    String agentRole = 'Zen',
    int agentDepth = 0,
    bool silentThoughts = false,
    bool isUiRecovery = false,
  }) async* {
    final effectiveMode = modeOverride ?? hybridMode;
    final hasTools = toolDeclarations != null && toolDeclarations.isNotEmpty;
    final hasImage = imageBytes != null && imageBytes.isNotEmpty;
    final requestedThinking = isUiRecovery
        ? 'xhigh'
        : (thinkingLevel ?? (hasTools || hasImage ? 'high' : null));
    final needsAgenticHydrogen = isUiRecovery ||
        hasImage ||
        (hasTools && _promptLikelyNeedsTools(prompt)) ||
        (requestedThinking != null &&
            (requestedThinking == 'high' || requestedThinking == 'xhigh'));

    // 1. On-device model first when mode == preferOnDevice or onlyOnDevice
    if (effectiveMode == HybridInferenceMode.onlyOnDevice ||
        (effectiveMode == HybridInferenceMode.preferOnDevice &&
            !needsAgenticHydrogen)) {
      final nanoOut = await _tryGeminiNano(
        prompt: prompt,
        systemPrompt: systemPrompt,
        temperature: temperature,
      );
      if (nanoOut != null && nanoOut.isNotEmpty) {
        final res = HybridInferenceResult(
          output: nanoOut,
          modelUsed: geminiNanoModel,
          providerUsed: 'on_device_gemini_nano',
          usedOnDevice: true,
        );
        _lastResult = res;
        yield HybridStreamEvent(
          textDelta: nanoOut,
          finalResult: res,
          modelUsed: geminiNanoModel,
          agentRole: agentRole,
        );
        return;
      }
      if (effectiveMode == HybridInferenceMode.onlyOnDevice) {
        final fgHit = await liteRtEngine.dispatchOfflineIntent(
          prompt: prompt,
          dispatcher: dispatcher,
        );
        if (fgHit != null) {
          final record = <String, dynamic>{
            'tool': fgHit.prediction.toolName,
            'args': fgHit.prediction.arguments,
            'result': fgHit.result,
            'latency_ms': fgHit.prediction.latencyMs,
          };
          final outStr =
              'Executed ${fgHit.prediction.toolName} locally via LiteRT '
              'FunctionGemma (${fgHit.prediction.latencyMs} ms).';
          final res = HybridInferenceResult(
            output: outStr,
            modelUsed: LiteRtFunctionGemmaEngine.modelId,
            providerUsed: 'on_device_litert_ffi',
            usedOnDevice: true,
            executedTools: [record],
          );
          _lastResult = res;
          yield HybridStreamEvent(
            toolExecuted: record,
            textDelta: outStr,
            finalResult: res,
            modelUsed: LiteRtFunctionGemmaEngine.modelId,
            agentRole: agentRole,
          );
          return;
        }
        final localIntent = await _dispatchIfToolIntent(prompt);
        final res = HybridInferenceResult(
          output: localIntent ?? '',
          modelUsed: geminiNanoModel,
          providerUsed: localIntent != null
              ? 'local_tool_intent'
              : 'on_device_unavailable',
          usedOnDevice: true,
        );
        _lastResult = res;
        yield HybridStreamEvent(
          textDelta: res.output.isNotEmpty ? res.output : null,
          finalResult: res,
          modelUsed: geminiNanoModel,
          agentRole: agentRole,
        );
        return;
      }
    }

    // 2. Select primary cloud model: `gemini-4-hydrogen` for CUA/tools/vision/
    //    deep reasoning, `gemini-3.8-flash` when fast Flash requested.
    final primaryModel =
        (preferFastFlash && !needsAgenticHydrogen) ? flashModelName : modelName;
    final secondaryModel =
        primaryModel == modelName ? flashModelName : modelName;

    HybridInferenceResult? cloudRes;
    await for (final ev in _streamCloudModel(
      targetModel: primaryModel,
      prompt: prompt,
      systemPrompt: systemPrompt,
      toolDeclarations: toolDeclarations,
      temperature: temperature,
      thinkingLevel: requestedThinking,
      responseMimeType: responseMimeType,
      imageBytes: imageBytes,
      imageMimeType: imageMimeType,
      agentId: agentId,
      agentRole: agentRole,
      agentDepth: agentDepth,
      silentThoughts: silentThoughts,
    )) {
      if (ev.finalResult != null) {
        cloudRes = ev.finalResult;
      } else {
        yield ev;
      }
    }

    if (cloudRes == null && secondaryModel != primaryModel) {
      await for (final ev in _streamCloudModel(
        targetModel: secondaryModel,
        prompt: prompt,
        systemPrompt: systemPrompt,
        toolDeclarations: toolDeclarations,
        temperature: temperature,
        thinkingLevel: requestedThinking,
        responseMimeType: responseMimeType,
        imageBytes: imageBytes,
        imageMimeType: imageMimeType,
        agentId: agentId,
        agentRole: agentRole,
        agentDepth: agentDepth,
        silentThoughts: silentThoughts,
      )) {
        if (ev.finalResult != null) {
          cloudRes = ev.finalResult;
        } else {
          yield ev;
        }
      }
    }

    if (cloudRes != null) {
      _lastResult = cloudRes;
      yield HybridStreamEvent(
        finalResult: cloudRes,
        modelUsed: cloudRes.modelUsed,
        agentRole: agentRole,
      );
      return;
    }

    // 3. Offline fallback: AICore Gemini Nano then LiteRT FunctionGemma 270M
    if (effectiveMode == HybridInferenceMode.preferInCloud && !hasImage) {
      final nanoFallback = await _tryGeminiNano(
        prompt: prompt,
        systemPrompt: systemPrompt,
        temperature: temperature,
      );
      if (nanoFallback != null && nanoFallback.isNotEmpty) {
        final res = HybridInferenceResult(
          output: nanoFallback,
          modelUsed: geminiNanoModel,
          providerUsed: 'on_device_gemini_nano',
          usedOnDevice: true,
        );
        _lastResult = res;
        yield HybridStreamEvent(
          textDelta: nanoFallback,
          finalResult: res,
          modelUsed: geminiNanoModel,
          agentRole: agentRole,
        );
        return;
      }
    }

    // 4. Universal LiteRT FunctionGemma 270M FFI + offline mobile-actions tier
    final fgOffline = await liteRtEngine.dispatchOfflineIntent(
      prompt: prompt,
      dispatcher: dispatcher,
    );
    if (fgOffline != null) {
      final record = <String, dynamic>{
        'tool': fgOffline.prediction.toolName,
        'args': fgOffline.prediction.arguments,
        'result': fgOffline.result,
        'latency_ms': fgOffline.prediction.latencyMs,
      };
      final outStr =
          'Executed ${fgOffline.prediction.toolName} locally via LiteRT '
          'FunctionGemma (${fgOffline.prediction.latencyMs} ms).';
      final res = HybridInferenceResult(
        output: outStr,
        modelUsed: LiteRtFunctionGemmaEngine.modelId,
        providerUsed: 'on_device_litert_ffi',
        usedOnDevice: true,
        executedTools: [record],
      );
      _lastResult = res;
      yield HybridStreamEvent(
        toolExecuted: record,
        textDelta: outStr,
        finalResult: res,
        modelUsed: LiteRtFunctionGemmaEngine.modelId,
        agentRole: agentRole,
      );
      return;
    }

    // 4. Deterministic offline tool intent fallback
    final toolResult = await _dispatchIfToolIntent(prompt);
    if (toolResult != null) {
      final res = HybridInferenceResult(
        output: toolResult,
        modelUsed: primaryModel,
        providerUsed: 'local_tool_intent',
        usedOnDevice: true,
      );
      _lastResult = res;
      yield HybridStreamEvent(
        textDelta: toolResult,
        finalResult: res,
        modelUsed: primaryModel,
        agentRole: agentRole,
      );
      return;
    }

    final empty = HybridInferenceResult(
      output: '',
      modelUsed: primaryModel,
      providerUsed: 'unconfigured',
      usedOnDevice: false,
    );
    _lastResult = empty;
    yield HybridStreamEvent(
      finalResult: empty,
      modelUsed: primaryModel,
      agentRole: agentRole,
    );
  }

  Future<String?> _tryGeminiNano({
    required String prompt,
    String? systemPrompt,
    required double temperature,
  }) async {
    final available = _isNanoAvailable || await checkGeminiNanoAvailability();
    if (!available) {
      return null;
    }
    try {
      if (nanoInferenceRunner != null) {
        final out = await nanoInferenceRunner!(
          prompt: prompt,
          systemInstruction: systemPrompt,
          temperature: temperature,
        );
        if (out != null && out.trim().isNotEmpty) {
          return out.trim();
        }
      }
      if (androidBridge != null) {
        final out = await androidBridge!.generateWithGeminiNano(
          prompt: prompt,
          systemInstruction: systemPrompt,
          temperature: temperature,
        );
        if (out != null && out.trim().isNotEmpty) {
          return out.trim();
        }
      }
    } catch (e) {
      debugPrint('[DartanticFirebaseAgent] On-device fallback to cloud: $e');
    }
    return null;
  }

  Stream<HybridStreamEvent> _streamCloudModel({
    required String targetModel,
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
    required double temperature,
    String? thinkingLevel,
    String? responseMimeType,
    Uint8List? imageBytes,
    required String imageMimeType,
    required String agentId,
    required String agentRole,
    required int agentDepth,
    required bool silentThoughts,
  }) async* {
    // BYOK providers (OpenRouter, NVIDIA NIM) use opaque model IDs and do
    // not support Gemini thinking options or extended thinking.
    final isByok = bypassModelSanitization && customProviderOverride == null;
    final cleanTarget = bypassModelSanitization
        ? targetModel.trim()
        : GeminiLiveClient.sanitizeModelId(targetModel);
    final isGemini4 = !bypassModelSanitization &&
        cleanTarget.toLowerCase().startsWith('gemini-4');
    // Official Gemini 4 Hydrogen API guidance: omit temperature/topP/topK.
    final effectiveTemp = isGemini4 ? null : temperature;
    final normalizedLevel =
        isByok || thinkingLevel == null || thinkingLevel.isEmpty
            ? (isGemini4 ? 'high' : null)
            : GeminiLiveClient.normalizeThinkingLevelForModel(
                cleanTarget,
                thinkingLevel,
              );
    final enableThinking = !isByok &&
        !silentThoughts &&
        (isGemini4 || (normalizedLevel != null && normalizedLevel.isNotEmpty));

    final phase = ToolDispatcher.isComputerUseRequest(prompt)
        ? AgentThoughtPhase.computerUse
        : AgentThoughtPhase.reasoning;

    final session = thoughtBus.startSession(
      agentId: agentId,
      agentRole: agentRole,
      model: cleanTarget,
      phase: phase,
      depth: agentDepth,
      silent: silentThoughts,
    );

    final history = <ChatMessage>[
      if (systemPrompt != null && systemPrompt.trim().isNotEmpty)
        ChatMessage(
          role: ChatMessageRole.system,
          parts: [TextPart(systemPrompt.trim())],
        ),
    ];
    final attachments = <Part>[
      if (imageBytes != null && imageBytes.isNotEmpty)
        DataPart(imageBytes, mimeType: imageMimeType),
    ];

    try {
      // Path A: Custom injected Dartantic Provider (tests / custom routing /
      // BYOK OpenAI-compatible providers like OpenRouter and NVIDIA NIM).
      final overrideProvider = customProviderOverride ?? byokProvider;
      if (overrideProvider != null) {
        final res = await _runDartanticAgentStream(
          buildAgent: (tools) => Agent.forProvider(
            overrideProvider,
            chatModelName: cleanTarget,
            tools: tools,
            temperature: effectiveTemp,
            enableThinking: enableThinking,
          ),
          providerLabel: 'dartantic_${overrideProvider.name}',
          cleanTarget: cleanTarget,
          prompt: prompt,
          history: history,
          attachments: attachments,
          toolDeclarations: toolDeclarations,
          agentRole: agentRole,
          session: session,
        );
        if (res != null) {
          await for (final ev in res) {
            yield ev;
          }
          return;
        }
      }

      // Path B: Firebase AI Logic (`dartantic_firebase_ai`) when ready
      if (_isFirebaseInitialized()) {
        final provider = FirebaseAIProvider(
          backend: useVertex
              ? FirebaseAIBackend.vertexAI
              : FirebaseAIBackend.googleAI,
        );
        final hasTools =
            toolDeclarations != null && toolDeclarations.isNotEmpty;
        final firebaseOpts = FirebaseAIChatModelOptions(
          maxOutputTokens: isGemini4 ? 65536 : null,
          responseMimeType: hasTools ? null : responseMimeType,
        );
        final res = await _runDartanticAgentStream(
          buildAgent: (tools) => Agent.forProvider(
            provider,
            chatModelName: cleanTarget,
            tools: tools,
            temperature: effectiveTemp,
            enableThinking: enableThinking,
            chatModelOptions: firebaseOpts,
          ),
          providerLabel: 'firebase_ai_logic',
          cleanTarget: cleanTarget,
          prompt: prompt,
          history: history,
          attachments: attachments,
          toolDeclarations: toolDeclarations,
          agentRole: agentRole,
          session: session,
        );
        if (res != null) {
          await for (final ev in res) {
            yield ev;
          }
          return;
        }
      }

      // Path C: Dartantic GoogleProvider when API key available (e.g. Linux)
      String? resolvedApiKey = geminiClient?.apiKey;
      if ((resolvedApiKey == null || resolvedApiKey.isEmpty) &&
          apiKeyProvider != null) {
        try {
          resolvedApiKey = await apiKeyProvider!();
        } catch (_) {}
      }

      if (geminiClient == null &&
          resolvedApiKey != null &&
          resolvedApiKey.isNotEmpty) {
        final googleProvider = GoogleProvider(apiKey: resolvedApiKey);
        final hasTools =
            toolDeclarations != null && toolDeclarations.isNotEmpty;
        final googleOpts = GoogleChatModelOptions(
          maxOutputTokens: isGemini4 ? 65536 : null,
          responseMimeType: hasTools ? null : responseMimeType,
          thinkingLevel: _mapGoogleThinkingLevel(normalizedLevel),
        );
        final res = await _runDartanticAgentStream(
          buildAgent: (tools) => Agent.forProvider(
            googleProvider,
            chatModelName: cleanTarget,
            tools: tools,
            temperature: effectiveTemp,
            enableThinking: enableThinking,
            chatModelOptions: googleOpts,
          ),
          providerLabel: 'dartantic_google',
          cleanTarget: cleanTarget,
          prompt: prompt,
          history: history,
          attachments: attachments,
          toolDeclarations: toolDeclarations,
          agentRole: agentRole,
          session: session,
        );
        if (res != null) {
          await for (final ev in res) {
            yield ev;
          }
          return;
        }
      }

      // Path D: GeminiLiveClient SSE (`:streamGenerateContent?alt=sse`)
      if (geminiClient != null) {
        final toolResult = await _dispatchIfToolIntent(prompt);
        if (toolResult != null) {
          final result = HybridInferenceResult(
            output: toolResult,
            modelUsed: cleanTarget,
            providerUsed: 'local_tool_intent',
            usedOnDevice: true,
          );
          yield HybridStreamEvent(
            textDelta: toolResult,
            finalResult: result,
            modelUsed: cleanTarget,
            agentRole: agentRole,
          );
          return;
        }

        try {
          final hasTools =
              toolDeclarations != null && toolDeclarations.isNotEmpty;
          final effectiveMime = hasTools ? null : responseMimeType;
          final outputBuf = StringBuffer();
          final thoughtBuf = StringBuffer();
          Map<String, dynamic>? fnCall;

          await for (final chunk in geminiClient!.streamGenerateContent(
            prompt: prompt,
            systemInstruction: systemPrompt,
            toolDeclarations: toolDeclarations,
            temperature: temperature,
            modelOverride: cleanTarget,
            thinkingLevel: normalizedLevel,
            includeThoughts: enableThinking,
            responseMimeType: effectiveMime,
            imageBytes: imageBytes,
            imageMimeType: imageMimeType,
          )) {
            if (chunk.thoughtDelta != null && chunk.thoughtDelta!.isNotEmpty) {
              thoughtBuf.write(chunk.thoughtDelta!);
              session.addDelta(chunk.thoughtDelta!);
              yield HybridStreamEvent(
                thoughtDelta: chunk.thoughtDelta,
                modelUsed: cleanTarget,
                agentRole: agentRole,
              );
            }
            if (chunk.functionCall != null) {
              fnCall = chunk.functionCall;
            }
            if (chunk.textDelta != null && chunk.textDelta!.isNotEmpty) {
              outputBuf.write(chunk.textDelta!);
              yield HybridStreamEvent(
                textDelta: chunk.textDelta,
                modelUsed: cleanTarget,
                agentRole: agentRole,
              );
            }
          }

          final finalText = fnCall != null
              ? _encodeToolCallJson(fnCall)
              : outputBuf.toString().trim();

          final result = HybridInferenceResult(
            output: finalText,
            thinking: thoughtBuf.toString().trim(),
            modelUsed: cleanTarget,
            providerUsed: 'gemini_sse_stream',
            usedOnDevice: false,
          );
          yield HybridStreamEvent(
            finalResult: result,
            modelUsed: cleanTarget,
            agentRole: agentRole,
          );
          return;
        } catch (e) {
          debugPrint('[DartanticFirebaseAgent] SSE ($cleanTarget) error: $e');
        }
      }
    } finally {
      session.complete();
    }
  }

  Future<Stream<HybridStreamEvent>?> _runDartanticAgentStream({
    required Agent Function(List<Tool<Map<String, dynamic>>>? tools) buildAgent,
    required String providerLabel,
    required String cleanTarget,
    required String prompt,
    required List<ChatMessage> history,
    required List<Part> attachments,
    required List<Map<String, dynamic>>? toolDeclarations,
    required String agentRole,
    required ThoughtSession session,
  }) async {
    final controller = StreamController<HybridStreamEvent>.broadcast();
    final executedTools = <Map<String, dynamic>>[];
    final outputBuf = StringBuffer();
    final thoughtBuf = StringBuffer();
    var emittedAny = false;
    Object? streamFailure;

    final dartanticTools = _buildDartanticTools(
      toolDeclarations,
      executedTools,
      onToolStarting: (toolName) {
        session.emitBeat(
          'Running ${toolName.replaceAll('_', ' ')}…',
          phaseOverride: AgentThoughtPhase.toolExecution,
        );
      },
      onToolCompleted: (record) {
        if (!controller.isClosed) {
          controller.add(
            HybridStreamEvent(
              toolExecuted: record,
              modelUsed: cleanTarget,
              agentRole: agentRole,
            ),
          );
        }
      },
    );

    final agent = buildAgent(dartanticTools);
    final bufferedEarlyEvents = <HybridStreamEvent>[];
    final firstChunkReady = Completer<bool>();

    () async {
      try {
        await for (final chunk in agent.sendStream(
          prompt,
          history: history,
          attachments: attachments,
        )) {
          if (!firstChunkReady.isCompleted) {
            firstChunkReady.complete(true);
          }
          emittedAny = true;

          final thought = chunk.thinking;
          if (thought != null && thought.isNotEmpty) {
            thoughtBuf.write(thought);
            session.addDelta(thought);
            controller.add(
              HybridStreamEvent(
                thoughtDelta: thought,
                modelUsed: cleanTarget,
                agentRole: agentRole,
              ),
            );
          }

          if (chunk.output.isNotEmpty) {
            outputBuf.write(chunk.output);
            controller.add(
              HybridStreamEvent(
                textDelta: chunk.output,
                modelUsed: cleanTarget,
                agentRole: agentRole,
              ),
            );
          }
        }

        if (!firstChunkReady.isCompleted) {
          firstChunkReady.complete(emittedAny || executedTools.isNotEmpty);
        }

        controller.add(
          HybridStreamEvent(
            finalResult: HybridInferenceResult(
              output: outputBuf.toString().trim(),
              thinking: thoughtBuf.toString().trim(),
              modelUsed: cleanTarget,
              providerUsed: providerLabel,
              usedOnDevice: false,
              executedTools: executedTools,
            ),
            modelUsed: cleanTarget,
            agentRole: agentRole,
          ),
        );
      } catch (e) {
        streamFailure = e;
        debugPrint(
          '[DartanticFirebaseAgent] $providerLabel ($cleanTarget) stream: $e',
        );
        if (!firstChunkReady.isCompleted) {
          firstChunkReady.complete(false);
        }
      } finally {
        await controller.close();
      }
    }();

    // Buffer events emitted prior to firstChunkReady so none are dropped!
    final sub = controller.stream.listen(bufferedEarlyEvents.add);
    final ok = await firstChunkReady.future;
    await sub.cancel();

    if (!ok && streamFailure != null && bufferedEarlyEvents.isEmpty) {
      return null;
    }

    Stream<HybridStreamEvent> replayAndContinue() async* {
      for (final ev in bufferedEarlyEvents) {
        yield ev;
      }
      if (!controller.isClosed) {
        await for (final ev in controller.stream) {
          yield ev;
        }
      }
    }

    return replayAndContinue();
  }

  static String _encodeToolCallJson(Map<String, dynamic> fnCall) {
    final tool = fnCall['tool']?.toString() ?? '';
    final args = fnCall['args'] ?? const <String, dynamic>{};
    return '{"action":"tool_call","tool":"$tool","args":${_jsonSafe(args)}}';
  }

  static String _jsonSafe(Object? value) {
    if (value == null) return 'null';
    if (value is num || value is bool) return value.toString();
    if (value is String) {
      final escaped = value
          .replaceAll(r'\', r'\\')
          .replaceAll('"', r'\"')
          .replaceAll('\n', r'\n');
      return '"$escaped"';
    }
    if (value is List) {
      return '[${value.map(_jsonSafe).join(',')}]';
    }
    if (value is Map) {
      final entries = value.entries
          .map((e) => '${_jsonSafe(e.key.toString())}:${_jsonSafe(e.value)}')
          .join(',');
      return '{$entries}';
    }
    return _jsonSafe(value.toString());
  }

  static GoogleThinkingLevel? _mapGoogleThinkingLevel(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'low':
      case 'minimal':
        return GoogleThinkingLevel.low;
      case 'medium':
        return GoogleThinkingLevel.medium;
      case 'high':
      case 'xhigh':
        return GoogleThinkingLevel.high;
      default:
        return null;
    }
  }

  bool _isFirebaseInitialized() {
    try {
      return Firebase.apps.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  List<Tool<Map<String, dynamic>>>? _buildDartanticTools(
    List<Map<String, dynamic>>? declarations,
    List<Map<String, dynamic>> executedLog, {
    void Function(String toolName)? onToolStarting,
    void Function(Map<String, dynamic> record)? onToolCompleted,
  }) {
    if (declarations == null || declarations.isEmpty) {
      return null;
    }
    final tools = <Tool<Map<String, dynamic>>>[];
    for (final decl in declarations) {
      final name = decl['name']?.toString() ?? '';
      if (name.isEmpty) {
        continue;
      }
      final description = decl['description']?.toString() ?? name;
      final rawParams = decl['parameters'];
      final normalizedSchema = _normalizeSchemaMap(
        rawParams is Map
            ? Map<String, dynamic>.from(rawParams)
            : const <String, dynamic>{'type': 'object', 'properties': {}},
      );
      tools.add(
        Tool<Map<String, dynamic>>(
          name: name,
          description: description,
          inputSchema: Schema.fromMap(normalizedSchema),
          inputFromJson: (json) => json,
          onCall: (args) async {
            onToolStarting?.call(name);
            final res = await dispatcher.dispatch(
              toolName: name,
              args: args,
            );
            final record = <String, dynamic>{
              'tool': name,
              'args': args,
              'result': res,
            };
            executedLog.add(record);
            onToolCompleted?.call(record);
            return res;
          },
        ),
      );
    }
    return tools.isEmpty ? null : tools;
  }

  static Map<String, Object?> _normalizeSchemaMap(Map<String, dynamic> raw) {
    final result = <String, Object?>{};
    final type = (raw['type']?.toString() ?? 'object').toLowerCase();
    result['type'] = type;

    if (raw['description'] != null) {
      result['description'] = raw['description'].toString();
    }
    if (raw['nullable'] is bool) {
      result['nullable'] = raw['nullable'] as bool;
    }
    if (raw['format'] != null) {
      result['format'] = raw['format'].toString();
    }
    if (raw['enum'] is List) {
      result['enum'] = (raw['enum'] as List).map((e) => e.toString()).toList();
    }
    if (raw['required'] is List) {
      result['required'] =
          (raw['required'] as List).map((e) => e.toString()).toList();
    }

    if (type == 'object') {
      final propsOut = <String, Object?>{};
      final rawProps = raw['properties'];
      if (rawProps is Map) {
        for (final entry in rawProps.entries) {
          final key = entry.key.toString();
          final val = entry.value;
          if (val is Map) {
            propsOut[key] = _normalizeSchemaMap(Map<String, dynamic>.from(val));
          } else {
            propsOut[key] = const <String, Object?>{'type': 'string'};
          }
        }
      }
      result['properties'] = propsOut;
    } else if (type == 'array') {
      final rawItems = raw['items'];
      if (rawItems is Map) {
        result['items'] = _normalizeSchemaMap(
          Map<String, dynamic>.from(rawItems),
        );
      } else {
        result['items'] = const <String, Object?>{'type': 'string'};
      }
    }

    return result;
  }

  static bool _promptLikelyNeedsTools(String prompt) {
    final lower = prompt.toLowerCase();
    const actionKeywords = <String>[
      'open ',
      'launch ',
      'click ',
      'tap ',
      'type ',
      'scroll',
      'screenshot',
      'screen',
      'window',
      'remember',
      'save memory',
      'forget',
      'recall',
      'workflow',
      'schedule',
      'skill',
      'plan ',
      'search ',
      'battery',
      'status',
      'call ',
      'sms',
      'message',
      'shell',
      'command',
      'pc ',
      'desktop',
      'volume',
      'clipboard',
      'brightness',
      'flashlight',
      'alarm',
      'timer',
    ];
    for (final kw in actionKeywords) {
      if (lower.contains(kw)) {
        return true;
      }
    }
    return false;
  }

  Future<String?> _dispatchIfToolIntent(String prompt) async {
    final lower = prompt.toLowerCase();
    if (lower.startsWith('save memory:') || lower.startsWith('remember:')) {
      final content = prompt.substring(prompt.indexOf(':') + 1).trim();
      final res = await dispatcher.dispatch(
        toolName: 'save_memory',
        args: {'content': content},
      );
      return 'Memory stored via Dartantic: ${res['status']}';
    }
    return null;
  }

  /// Builds an isolated Firebase AI Logic [Agent] scoped to [allowedToolNames].
  ///
  /// Each sub-agent role (e.g. "Calendar Assistant", "Mail Assistant") gets its
  /// own [Agent] instance with only the tools in [allowedToolNames] registered.
  /// All inference goes through Firebase AI Logic — either via the
  /// [customProviderOverride] injected at construction time (useful for tests)
  /// or directly through [FirebaseAIProvider] (production).
  ///
  /// Pass [mcpServerNames] to merge tools from registered MCP servers into the
  /// agent's tool set. Only MCP tool names present in [allowedToolNames] are
  /// included (the allow-list applies to both dispatcher tools and MCP tools).
  ///
  /// [onToolCompleted] is called after every successful tool execution so the
  /// caller can record history without coupling to agent internals.
  Future<Agent> buildScopedAgent({
    required String role,
    required List<String> allowedToolNames,
    required String targetModel,
    required List<Map<String, dynamic>> Function() onBuildToolLog,
    void Function(String toolName)? onToolStarting,
    void Function(Map<String, dynamic> record)? onToolCompleted,
    List<String> mcpServerNames = const [],
    double? temperature,
    bool enableThinking = true,
  }) async {
    // 1. Build dispatcher-backed tools filtered to the allow-list.
    //    Declarations are merged from the Android and Desktop sets; dedupe by
    //    name so shared tools (e.g. `remember`) aren't registered twice.
    final seenNames = <String>{};
    final allDecls = <Map<String, dynamic>>[
      ...ToolDefinitions.getAllDeclarations(isAndroid: true),
      ...ToolDefinitions.getAllDeclarations(isAndroid: false),
    ].where((d) {
      final name = d['name']?.toString();
      return name != null &&
          seenNames.add(name) &&
          allowedToolNames.contains(name);
    }).toList();

    final executedLog = onBuildToolLog();
    final dispatcherTools = _buildDartanticTools(
          allDecls,
          executedLog,
          onToolStarting: onToolStarting,
          onToolCompleted: onToolCompleted,
        ) ??
        [];

    // 2. Merge MCP tools from named registered servers.
    //    Only tool names that appear in allowedToolNames are included
    //    (deny-by-default applies to MCP tools too).
    final mcpTools = <Tool<Map<String, dynamic>>>[];
    for (final serverName in mcpServerNames) {
      final client = _mcpRegistry[serverName];
      if (client == null) {
        debugPrint(
          '[DartanticFirebaseAgent] buildScopedAgent: MCP server '
          '"$serverName" not registered — skipping.',
        );
        continue;
      }
      try {
        final serverTools = await client.listTools();
        for (final tool in serverTools) {
          if (allowedToolNames.isEmpty ||
              allowedToolNames.contains(tool.name)) {
            // Wrap in an execution-logging shim identical to dispatcher tools.
            mcpTools.add(
              Tool<Map<String, dynamic>>(
                name: tool.name,
                description: tool.description,
                inputSchema: tool.inputSchema,
                inputFromJson: (json) => json,
                onCall: (args) async {
                  onToolStarting?.call(tool.name);
                  final res = await tool.onCall(args);
                  final record = <String, dynamic>{
                    'tool': tool.name,
                    'args': args,
                    'result': res,
                    'mcp_server': serverName,
                  };
                  executedLog.add(record);
                  onToolCompleted?.call(record);
                  return res;
                },
              ),
            );
          }
        }
        debugPrint(
          '[DartanticFirebaseAgent] MCP "$serverName" contributed '
          '${mcpTools.length} tools to "$role" agent.',
        );
      } catch (e) {
        debugPrint(
          '[DartanticFirebaseAgent] MCP "$serverName" listTools failed: $e',
        );
      }
    }

    final allTools = [...dispatcherTools, ...mcpTools];

    final isByok = bypassModelSanitization && customProviderOverride == null;
    final cleanModel = bypassModelSanitization
        ? targetModel.trim()
        : GeminiLiveClient.sanitizeModelId(
            targetModel,
            fallback: defaultHydrogenModel,
          );
    final isGemini4 = !bypassModelSanitization &&
        cleanModel.toLowerCase().startsWith('gemini-4');
    final effectiveTemp = isGemini4 ? null : temperature;
    final firebaseOpts = FirebaseAIChatModelOptions(
      maxOutputTokens: isGemini4 ? 65536 : null,
    );

    // Prefer custom provider (test injection), then BYOK provider, then
    // Firebase AI Logic.
    final provider = customProviderOverride ??
        byokProvider ??
        FirebaseAIProvider(
          backend: useVertex
              ? FirebaseAIBackend.vertexAI
              : FirebaseAIBackend.googleAI,
        );
    final isFirebaseProvider = provider is FirebaseAIProvider;

    // Eagerly instantiate the chat model so provider-level tool registration
    // and model validation happen at build time rather than first send.
    provider.createChatModel(
      name: cleanModel,
      tools: allTools.isEmpty ? null : allTools,
      temperature: effectiveTemp,
      enableThinking: !isByok && enableThinking && isGemini4,
      options: isFirebaseProvider ? firebaseOpts : null,
    );

    return Agent.forProvider(
      provider,
      chatModelName: cleanModel,
      tools: allTools.isEmpty ? null : allTools,
      temperature: effectiveTemp,
      enableThinking: !isByok && enableThinking && isGemini4,
      chatModelOptions: isFirebaseProvider ? firebaseOpts : null,
    );
  }
}
