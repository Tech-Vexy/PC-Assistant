import 'dart:async';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:flutter/foundation.dart';

import '../../features/tools/tool_definition.dart';
import '../../features/tools/tool_dispatcher.dart';
import '../agent/agent_thought_bus.dart';
import '../agent/conversation_history.dart';
import '../agent/trajectory_journal.dart';
import '../database/local_database.dart';
import 'decision_engine.dart';
import 'llm_client.dart';

/// Structured telemetry and output from a cloud inference turn.
class InferenceResult {
  final String output;
  final String thinking;
  final String modelUsed;
  final String providerUsed;
  final List<Map<String, dynamic>> executedTools;

  const InferenceResult({
    required this.output,
    this.thinking = '',
    required this.modelUsed,
    required this.providerUsed,
    this.executedTools = const [],
  });
}

/// Incremental event yielded by [CloudInferenceAgent.streamPrompt].
class InferenceStreamEvent {
  final String? thoughtDelta;
  final String? textDelta;
  final Map<String, dynamic>? toolExecuted;
  final InferenceResult? finalResult;

  /// Populated when the cloud request failed. [finalResult] still carries a
  /// user-presentable `output` so callers that only read the result surface
  /// the failure instead of an empty response.
  final String? error;
  final String modelUsed;
  final String agentRole;

  const InferenceStreamEvent({
    this.thoughtDelta,
    this.textDelta,
    this.toolExecuted,
    this.finalResult,
    this.error,
    required this.modelUsed,
    this.agentRole = 'Zen',
  });
}

/// Adapter interface abstracting the cloud inference agent.
abstract class AgentEngine {
  Future<String> sendPrompt({
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
  });

  Future<void> initialize();
  bool get isReady;
}

/// Cloud Inference Agent implementation.
///
/// Orchestrates streaming Chain-of-Thought and function calling through the
/// configured cloud provider — **NVIDIA NIM** (`integrate.api.nvidia.com`,
/// OpenAI-compatible) by default, with BYOK alternatives (OpenRouter, custom
/// [Provider] / [LlmClient] injections).
class CloudInferenceAgent implements AgentEngine {
  /// Fallback cloud model used when no provider model is configured.
  /// Mirrors the head of the NVIDIA NIM fallback chain in
  /// `ByokProviderCatalog.nvidiaNim`.
  static const String defaultPrimaryModel = 'nvidia/nemotron-3-ultra-550b-a55b';
  static const String defaultFastModel = 'z-ai/glm-5.3-flash';

  /// Evaluates prompt and context to determine whether a task requires deep
  /// multi-step reasoning vs. fast handling.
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
  final AgentThoughtBus thoughtBus;
  final Provider? customProviderOverride;

  /// Optional BYOK provider (NVIDIA NIM, OpenRouter, ...) resolved from
  /// KeyVault via `ByokProviderCatalog`. When set, cloud calls route through
  /// this OpenAI-compatible provider.
  final Provider? byokProvider;

  /// Optional raw-HTTP [LlmClient] used as the cloud provider when no
  /// Dartantic [Provider] override is supplied. Also provides the default
  /// cloud model name.
  final LlmClient? llmClient;

  /// Optional NIM decision-model engine used to refine task-complexity
  /// routing when the keyword heuristic is inconclusive. Null → heuristic
  /// only.
  final DecisionEngine? decisionEngine;

  bool _isReady = false;
  InferenceResult? _lastResult;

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
    debugPrint('[CloudInferenceAgent] MCP server registered: $name');
  }

  /// Removes and disposes a previously registered MCP server by [name].
  /// Returns `true` if the server was found and removed.
  bool unregisterMcpServer(String name) {
    final existing = _mcpRegistry.remove(name);
    existing?.dispose();
    if (existing != null) {
      debugPrint('[CloudInferenceAgent] MCP server unregistered: $name');
    }
    return existing != null;
  }

  /// Returns the names of all currently registered MCP servers.
  List<String> get registeredMcpServers => List.unmodifiable(_mcpRegistry.keys);

  CloudInferenceAgent({
    required this.dispatcher,
    required this.database,
    AgentThoughtBus? thoughtBus,
    this.customProviderOverride,
    this.byokProvider,
    this.llmClient,
    this.decisionEngine,
    String? modelName,
    String? flashModelName,
  }) : thoughtBus = thoughtBus ?? AgentThoughtBus.instance,
       modelName = (modelName != null && modelName.trim().isNotEmpty)
           ? modelName.trim()
           : (llmClient?.model ?? defaultPrimaryModel),
       flashModelName =
           (flashModelName != null && flashModelName.trim().isNotEmpty)
           ? flashModelName.trim()
           : (llmClient?.effectiveFastModel ?? defaultFastModel);

  @override
  bool get isReady => _isReady;

  /// True when a cloud provider (NIM key, BYOK key, or injected client) is
  /// configured and inference can be attempted.
  bool get isConfigured => cloudProvider != null;

  bool _supportsExtendedThinking(Provider provider) {
    const unsupportedProviderIds = {'nvidia_nim', 'openrouter'};
    return provider is! OpenAIProvider &&
        !unsupportedProviderIds.contains(provider.name.toLowerCase());
  }

  /// Metadata from the most recent [sendPromptResult] / [streamPrompt].
  InferenceResult? get lastResult => _lastResult;

  /// The resolved cloud [Provider] for Dartantic agents, or null when no
  /// cloud credentials are configured.
  Provider? get cloudProvider =>
      customProviderOverride ?? byokProvider ?? llmClient?.dartanticProvider;

  @override
  Future<void> initialize() async {
    try {
      _isReady = true;
      debugPrint(
        '[CloudInferenceAgent] Ready — agent: $modelName, '
        'flash: $flashModelName, cloud: ${cloudProvider != null}',
      );
    } catch (e) {
      debugPrint('[CloudInferenceAgent] Init warning (fallback active): $e');
      _isReady = false;
    }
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
    String agentId = 'zen_orchestrator',
    String agentRole = 'Zen',
    int agentDepth = 0,
    bool silentThoughts = false,
    List<AgentHistoryTurn>? priorMessages,
  }) async {
    final res = await sendPromptResult(
      prompt: prompt,
      systemPrompt: systemPrompt,
      toolDeclarations: toolDeclarations,
      temperature: temperature,
      thinkingLevel: thinkingLevel,
      responseMimeType: responseMimeType,
      preferFastFlash: preferFastFlash,
      imageBytes: imageBytes,
      imageMimeType: imageMimeType,
      agentId: agentId,
      agentRole: agentRole,
      agentDepth: agentDepth,
      silentThoughts: silentThoughts,
      priorMessages: priorMessages,
    );
    return res.output;
  }

  /// Executes a streaming turn and collects the final [InferenceResult]
  /// while still publishing real-time CoT chunks onto [thoughtBus].
  Future<InferenceResult> sendPromptResult({
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.4,
    String? thinkingLevel,
    String? responseMimeType,
    bool preferFastFlash = false,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    String agentId = 'zen_orchestrator',
    String agentRole = 'Zen',
    int agentDepth = 0,
    bool silentThoughts = false,
    bool isUiRecovery = false,
    List<AgentHistoryTurn>? priorMessages,
  }) async {
    InferenceResult? completed;
    await for (final event in streamPrompt(
      prompt: prompt,
      systemPrompt: systemPrompt,
      toolDeclarations: toolDeclarations,
      temperature: temperature,
      thinkingLevel: thinkingLevel,
      responseMimeType: responseMimeType,
      preferFastFlash: preferFastFlash,
      imageBytes: imageBytes,
      imageMimeType: imageMimeType,
      agentId: agentId,
      agentRole: agentRole,
      agentDepth: agentDepth,
      silentThoughts: silentThoughts,
      isUiRecovery: isUiRecovery,
      priorMessages: priorMessages,
    )) {
      if (event.finalResult != null) {
        completed = event.finalResult;
      }
    }
    final fallback =
        completed ??
        InferenceResult(
          output: '',
          modelUsed: modelName,
          providerUsed: 'unconfigured',
        );
    _lastResult = fallback;
    return fallback;
  }

  /// Streams Chain-of-Thought (`thoughtDelta`), live tool executions
  /// (`toolExecuted`), incremental text (`textDelta`), and the completed
  /// [InferenceResult] from the configured cloud provider (NVIDIA NIM by
  /// default). Cloud failures surface as [InferenceStreamEvent.error] plus a
  /// final result whose `output` describes the failure.
  Stream<InferenceStreamEvent> streamPrompt({
    required String prompt,
    String? systemPrompt,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.4,
    String? thinkingLevel,
    String? responseMimeType,
    bool preferFastFlash = false,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    String agentId = 'zen_orchestrator',
    String agentRole = 'Zen',
    int agentDepth = 0,
    bool silentThoughts = false,
    bool isUiRecovery = false,
    List<AgentHistoryTurn>? priorMessages,
  }) async* {
    final hasTools = toolDeclarations != null && toolDeclarations.isNotEmpty;
    final hasImage = imageBytes != null && imageBytes.isNotEmpty;
    var needsAgenticCloud =
        isUiRecovery ||
        hasImage ||
        (hasTools && _promptLikelyNeedsTools(prompt)) ||
        isComplexTask(
          taskDescription: prompt,
          toolCount: toolDeclarations?.length ?? 0,
        );

    // Keyword heuristic said "simple" — let the decision model arbitrate
    // ambiguous prompts before committing to the fast tier.
    if (!needsAgenticCloud) {
      final decidedComplex = await decisionEngine?.isComplexTask(
        prompt: prompt,
        toolCount: toolDeclarations?.length ?? 0,
      );
      if (decidedComplex == true) needsAgenticCloud = true;
    }

    // Select primary cloud model: agentic model for CUA/tools/vision/
    // deep reasoning, fast model for simple turns.
    final primaryModel = (preferFastFlash && !needsAgenticCloud)
        ? flashModelName
        : modelName;
    final secondaryModel = primaryModel == modelName
        ? flashModelName
        : modelName;

    // Ordered, de-duplicated model candidates: the selected primary/secondary
    // pair first, then any provider-level fallback chain (e.g. the NIM model
    // list) carried by the LlmClient.
    final targets = <String>[];
    final seen = <String>{};
    void addTarget(String raw) {
      final id = raw.trim();
      if (id.isNotEmpty && seen.add(id)) targets.add(id);
    }

    addTarget(primaryModel);
    addTarget(secondaryModel);
    for (final fallback in llmClient?.modelFallbacks ?? const <String>[]) {
      addTarget(fallback);
    }

    // Journal this turn for trajectory inspection/replay. Thought and text
    // deltas are aggregated and flushed once at the end to keep the event
    // table bounded; tool calls and errors are recorded as they happen.
    final journal = database.isInitialized
        ? TrajectoryJournal(db: database)
        : null;
    final runId =
        journal?.beginRun(
          agentId: agentId,
          role: agentRole,
          model: primaryModel,
          prompt: prompt,
        ) ??
        '';
    final thoughtAcc = StringBuffer();
    final textAcc = StringBuffer();
    var toolSeq = 0;

    InferenceResult? cloudRes;
    String? cloudError;
    try {
      for (final target in targets) {
        await for (final ev in _streamCloudModel(
          targetModel: target,
          prompt: prompt,
          systemPrompt: systemPrompt,
          priorMessages: priorMessages,
          toolDeclarations: toolDeclarations,
          temperature: temperature,
          imageBytes: imageBytes,
          imageMimeType: imageMimeType,
          agentId: agentId,
          agentRole: agentRole,
          agentDepth: agentDepth,
          silentThoughts: silentThoughts,
          thinkingLevel: thinkingLevel,
        )) {
          cloudError ??= ev.error;
          if (ev.thoughtDelta != null) thoughtAcc.write(ev.thoughtDelta);
          if (ev.textDelta != null) textAcc.write(ev.textDelta);
          if (ev.toolExecuted != null) {
            journal?.record(runId, 'tool_call', {
              'index': toolSeq++,
              'model': target,
              ...ev.toolExecuted!,
            });
          }
          if (ev.error != null) {
            journal?.record(runId, 'error', {
              'model': target,
              'error': ev.error,
            });
          }
          if (ev.finalResult != null) {
            cloudRes = ev.finalResult;
          } else {
            yield ev;
          }
        }
        if (cloudRes != null) break;
      }
    } finally {
      if (journal != null) {
        if (thoughtAcc.isNotEmpty) {
          journal.record(runId, 'thought', {'text': thoughtAcc.toString()});
        }
        if (textAcc.isNotEmpty) {
          journal.record(runId, 'text', {'text': textAcc.toString()});
        }
        if (cloudRes != null) {
          journal.record(runId, 'final_result', {
            'model': cloudRes.modelUsed,
            'provider': cloudRes.providerUsed,
            'tools_executed': cloudRes.executedTools.length,
            'output': cloudRes.output,
          });
          journal.finishRun(runId, 'completed');
        } else {
          journal.finishRun(runId, 'failed');
        }
      }
    }

    if (cloudRes != null) {
      _lastResult = cloudRes;
      yield InferenceStreamEvent(
        finalResult: cloudRes,
        modelUsed: cloudRes.modelUsed,
        agentRole: agentRole,
      );
      return;
    }

    // Cloud inference failed on every attempted model — surface the error
    // instead of silently returning an empty response.
    final message =
        cloudError ??
        'Cloud inference is unavailable. Configure an NVIDIA NIM API key '
            'in Settings → Configure models.';
    final errRes = InferenceResult(
      output: 'Error: $message',
      modelUsed: primaryModel,
      providerUsed: 'cloud_error',
    );
    _lastResult = errRes;
    yield InferenceStreamEvent(
      error: message,
      modelUsed: primaryModel,
      agentRole: agentRole,
    );
    yield InferenceStreamEvent(
      finalResult: errRes,
      modelUsed: primaryModel,
      agentRole: agentRole,
    );
  }

  Stream<InferenceStreamEvent> _streamCloudModel({
    required String targetModel,
    required String prompt,
    String? systemPrompt,
    List<AgentHistoryTurn>? priorMessages,
    List<Map<String, dynamic>>? toolDeclarations,
    required double temperature,
    Uint8List? imageBytes,
    required String imageMimeType,
    required String agentId,
    required String agentRole,
    required int agentDepth,
    required bool silentThoughts,
    String? thinkingLevel,
  }) async* {
    // Provider model IDs are opaque — no provider-specific sanitization.
    final cleanTarget = targetModel.trim();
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
      ...?priorMessages?.map(_historyTurnToChatMessage),
    ];
    final attachments = <Part>[
      if (imageBytes != null && imageBytes.isNotEmpty)
        DataPart(imageBytes, mimeType: imageMimeType),
    ];

    try {
      final provider = cloudProvider;
      if (provider == null) {
        yield InferenceStreamEvent(
          error:
              'No cloud inference provider configured. Set an NVIDIA NIM '
              'API key in Settings → Configure models.',
          modelUsed: cleanTarget,
          agentRole: agentRole,
        );
        return;
      }

      final res = await _runDartanticAgentStream(
        buildAgent: (tools) => Agent.forProvider(
          provider,
          chatModelName: cleanTarget,
          tools: tools,
          temperature: temperature,
          enableThinking:
              thinkingLevel != null &&
              thinkingLevel.trim().isNotEmpty &&
              _supportsExtendedThinking(provider),
        ),
        providerLabel: 'dartantic_${provider.name}',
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
      }
    } finally {
      session.complete();
    }
  }

  /// Maps a persisted conversation turn onto the provider's chat model.
  /// `assistant` rows map to [ChatMessageRole.model] (the dartantic
  /// equivalent of the assistant role).
  static ChatMessage _historyTurnToChatMessage(AgentHistoryTurn turn) {
    final role = switch (turn.role) {
      'assistant' => ChatMessageRole.model,
      'system' => ChatMessageRole.system,
      _ => ChatMessageRole.user,
    };
    return ChatMessage(role: role, parts: [TextPart(turn.text)]);
  }

  Future<Stream<InferenceStreamEvent>?> _runDartanticAgentStream({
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
    final controller = StreamController<InferenceStreamEvent>.broadcast();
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
            InferenceStreamEvent(
              toolExecuted: record,
              modelUsed: cleanTarget,
              agentRole: agentRole,
            ),
          );
        }
      },
    );

    final agent = buildAgent(dartanticTools);
    final bufferedEarlyEvents = <InferenceStreamEvent>[];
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
              InferenceStreamEvent(
                thoughtDelta: thought,
                modelUsed: cleanTarget,
                agentRole: agentRole,
              ),
            );
          }

          if (chunk.output.isNotEmpty) {
            outputBuf.write(chunk.output);
            controller.add(
              InferenceStreamEvent(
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
          InferenceStreamEvent(
            finalResult: InferenceResult(
              output: outputBuf.toString().trim(),
              thinking: thoughtBuf.toString().trim(),
              modelUsed: cleanTarget,
              providerUsed: providerLabel,
              executedTools: executedTools,
            ),
            modelUsed: cleanTarget,
            agentRole: agentRole,
          ),
        );
      } catch (e) {
        streamFailure = e;
        debugPrint(
          '[CloudInferenceAgent] $providerLabel ($cleanTarget) stream: $e',
        );
        final detail = e.toString();
        if (!controller.isClosed) {
          controller.add(
            InferenceStreamEvent(
              error: detail.length > 300
                  ? '${detail.substring(0, 300)}…'
                  : detail,
              modelUsed: cleanTarget,
              agentRole: agentRole,
            ),
          );
        }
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

    Stream<InferenceStreamEvent> replayAndContinue() async* {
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
            final res = await dispatcher.dispatch(toolName: name, args: args);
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
      result['required'] = (raw['required'] as List)
          .map((e) => e.toString())
          .toList();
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

  /// Builds an isolated cloud [Agent] scoped to [allowedToolNames].
  ///
  /// Each sub-agent role (e.g. "Calendar Assistant", "Mail Assistant") gets its
  /// own [Agent] instance with only the tools in [allowedToolNames] registered.
  /// All inference goes through the configured cloud provider — either via
  /// [customProviderOverride] (useful for tests) or [byokProvider] /
  /// [llmClient] (production: NVIDIA NIM by default).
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
    final allDecls =
        <Map<String, dynamic>>[
          ...ToolDefinitions.getAllDeclarations(isAndroid: true),
          ...ToolDefinitions.getAllDeclarations(isAndroid: false),
        ].where((d) {
          final name = d['name']?.toString();
          return name != null &&
              seenNames.add(name) &&
              allowedToolNames.contains(name);
        }).toList();

    final executedLog = onBuildToolLog();
    final dispatcherTools =
        _buildDartanticTools(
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
          '[CloudInferenceAgent] buildScopedAgent: MCP server '
          '"$serverName" not registered — skipping.',
        );
        continue;
      }
      try {
        final serverTools = await client.listTools();
        for (final tool in serverTools) {
          // Deny-by-default: an empty allow-list grants no MCP tools.
          if (allowedToolNames.contains(tool.name)) {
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
          '[CloudInferenceAgent] MCP "$serverName" contributed '
          '${mcpTools.length} tools to "$role" agent.',
        );
      } catch (e) {
        debugPrint(
          '[CloudInferenceAgent] MCP "$serverName" listTools failed: $e',
        );
      }
    }

    final allTools = [...dispatcherTools, ...mcpTools];

    final cleanModel = targetModel.trim().isNotEmpty
        ? targetModel.trim()
        : modelName;

    final provider = cloudProvider;
    if (provider == null) {
      throw StateError(
        'No cloud inference provider configured '
        '(set an NVIDIA NIM or BYOK API key in Settings).',
      );
    }

    return Agent.forProvider(
      provider,
      chatModelName: cleanModel,
      tools: allTools.isEmpty ? null : allTools,
      temperature: temperature,
      enableThinking: enableThinking && _supportsExtendedThinking(provider),
    );
  }
}
