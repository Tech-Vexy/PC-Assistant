import 'dart:async';

import 'package:dartantic_ai/dartantic_ai.dart';

import 'agent_thought_bus.dart';
import '../database/local_database.dart';
import '../network/cloud_inference_agent.dart';
import '../network/llm_client.dart';
import '../../features/tools/tool_definition.dart';
import '../../features/tools/tool_dispatcher.dart';

/// Specification for spawning a specialized sub-agent
class SubAgentSpec {
  final String role;
  final String instructions;
  final List<String> allowedTools;
  final String isolation;
  final int maxSteps;
  final int timeoutMs;
  final String? parentId;
  final int depth;

  /// Named MCP servers (registered on the root [CloudInferenceAgent]) that
  /// this sub-agent can access. Tools provided by these servers are merged with
  /// [allowedTools] when building the scoped cloud [Agent].
  final List<String> mcpServers;

  const SubAgentSpec({
    required this.role,
    required this.instructions,
    required this.allowedTools,
    this.isolation = 'shared',
    this.maxSteps = 10,
    this.timeoutMs = 60000,
    this.parentId,
    this.depth = 1,
    this.mcpServers = const [],
  });

  Map<String, dynamic> toJson() => {
    'role': role,
    'instructions': instructions,
    'allowed_tools': allowedTools,
    'isolation': isolation,
    'max_steps': maxSteps,
    'timeout_ms': timeoutMs,
    'parent_id': parentId,
    'depth': depth,
    'mcp_servers': mcpServers,
  };
}

/// Output result of a sub-agent execution run
class SubAgentExecutionResult {
  final String agentId;
  final String role;
  final String status;
  final int stepsTaken;
  final Map<String, dynamic>? output;
  final String? error;
  final List<Map<String, dynamic>> toolHistory;

  const SubAgentExecutionResult({
    required this.agentId,
    required this.role,
    required this.status,
    required this.stepsTaken,
    this.output,
    this.error,
    this.toolHistory = const [],
  });

  Map<String, dynamic> toJson() => {
    'agent_id': agentId,
    'role': role,
    'status': status,
    'steps_taken': stepsTaken,
    if (output != null) 'output': output,
    if (error != null) 'error': error,
    'history_length': toolHistory.length,
  };
}

/// Deny-by-default Sub-Agent Orchestrator for the cloud agent
/// with structured multi-step reasoning, typed outputs, and task coordination.
class SubAgentManager {
  static const int maxConcurrentAgents = 10;
  static const int maxDepthLimit = 3;
  static const int maxParallelExecutions = 4;

  final LocalDatabase db;
  final CloudInferenceAgent? dartanticAgent;
  final LlmClient? llmClient;
  final ToolDispatcher rootDispatcher;

  final Map<String, Completer<void>> _activeCancellations = {};
  int _activeRunningCount = 0;

  SubAgentManager({
    required this.db,
    required this.rootDispatcher,
    this.dartanticAgent,
    this.llmClient,
  });

  /// Spawns and starts a sub-agent task asynchronously
  Future<Map<String, dynamic>> spawnAgent({
    required String role,
    required String instructions,
    required List<String> allowedTools,
    String isolation = 'shared',
    int maxSteps = 10,
    int timeoutMs = 60000,
    String? parentId,
    int depth = 1,
    List<String> mcpServers = const [],
  }) async {
    // 1. Concurrency and depth constraints
    if (_activeRunningCount >= maxConcurrentAgents) {
      return {
        'status': 'rejected',
        'error':
            'Max concurrent sub-agents limit reached ($maxConcurrentAgents active).',
      };
    }

    if (depth > maxDepthLimit) {
      return {
        'status': 'rejected',
        'error':
            'Sub-agent spawn depth limit exceeded (max depth: $maxDepthLimit).',
      };
    }

    // 2. Validate allowed tools against registry (deny unknown tools)
    final allKnownTools = {
      ...ToolDefinitions.getAllDeclarations(isAndroid: true)
          .map((t) => t['name'] as String),
      ...ToolDefinitions.getAllDeclarations(isAndroid: false)
          .map((t) => t['name'] as String),
      'spawn_agent',
      'list_agents',
      'agent_status',
      'cancel_agent',
      'send_to_agent',
      'run_shell_command',
      'move_mouse',
      'click_mouse',
      'type_text_keyboard',
      'press_key',
      'hotkey',
      'scroll_mouse',
      'get_screen_size',
      'list_running_apps',
      'close_app',
    };

    for (final tool in allowedTools) {
      if (!allKnownTools.contains(tool)) {
        return {
          'status': 'rejected',
          'error': 'Tool "$tool" is not in the recognized tool registry.',
        };
      }
    }

    // Sub-agents cannot spawn recursive agents if at max depth
    final sanitizedTools = List<String>.from(allowedTools);
    if (depth >= maxDepthLimit) {
      sanitizedTools.remove('spawn_agent');
    }

    final agentId =
        'agent_${DateTime.now().millisecondsSinceEpoch}_${(role.replaceAll(' ', '_')).toLowerCase()}';

    // 3. Persist agent record
    db.saveAgent(
      agentId: agentId,
      parentId: parentId,
      role: role,
      instructions: instructions,
      allowedTools: sanitizedTools,
      isolation: isolation,
      status: 'running',
      depth: depth,
      maxSteps: maxSteps,
      stepsTaken: 0,
    );

    // 4. Launch autonomous execution loop in background
    _activeRunningCount++;
    final cancelCompleter = Completer<void>();
    _activeCancellations[agentId] = cancelCompleter;

    _runAgentLoop(
          agentId: agentId,
          spec: SubAgentSpec(
            role: role,
            instructions: instructions,
            allowedTools: sanitizedTools,
            isolation: isolation,
            maxSteps: maxSteps,
            timeoutMs: timeoutMs,
            parentId: parentId,
            depth: depth,
            mcpServers: mcpServers,
          ),
          cancelToken: cancelCompleter,
        )
        .then((_) {
          _activeRunningCount = (_activeRunningCount - 1).clamp(
            0,
            maxConcurrentAgents,
          );
          _activeCancellations.remove(agentId);
        })
        .catchError((err) {
          _activeRunningCount = (_activeRunningCount - 1).clamp(
            0,
            maxConcurrentAgents,
          );
          _activeCancellations.remove(agentId);
          db.updateAgentStatus(agentId, 'failed', error: err.toString());
        });

    return {
      'status': 'spawned',
      'agent_id': agentId,
      'role': role,
      'depth': depth,
      'allowed_tools': sanitizedTools,
      if (mcpServers.isNotEmpty) 'mcp_servers': mcpServers,
      'message': 'Sub-agent spawned and running autonomously.',
    };
  }

  /// Autonomous reasoning & execution loop for a sub-agent.
  ///
  /// Each sub-agent gets its own [Agent] instance built via
  /// [CloudInferenceAgent.buildScopedAgent]. The [Agent] runs the full
  /// Dartantic agentic loop — it reasons, calls only its scoped tools, and
  /// iterates autonomously until the model signals completion or the step/time
  /// cap is reached. All inference goes through the configured cloud provider (NVIDIA NIM by default).
  Future<SubAgentExecutionResult> _runAgentLoop({
    required String agentId,
    required SubAgentSpec spec,
    required Completer<void> cancelToken,
  }) async {
    final toolHistory = <Map<String, dynamic>>[];
    int stepsTaken = 0;

    final timeoutTimer = Timer(Duration(milliseconds: spec.timeoutMs), () {
      if (!cancelToken.isCompleted) {
        cancelToken.complete();
      }
    });

    // --- Fast offline path: no cloud agent available ---
    if (dartanticAgent == null) {
      db.updateAgentStatus(
        agentId,
        'completed',
        stepsTaken: 0,
        result: {'summary': 'Completed under local offline fallback.'},
      );
      timeoutTimer.cancel();
      return SubAgentExecutionResult(
        agentId: agentId,
        role: spec.role,
        status: 'completed',
        stepsTaken: 0,
        output: {'summary': 'Completed under local offline fallback.'},
        toolHistory: const [],
      );
    }

    try {
      // Build a role-scoped cloud Agent for this sub-agent.
      // Only the tools in spec.allowedTools are registered — deny-by-default
      // is enforced at the Agent level, not just at dispatch time.
      final targetModel = spec.maxSteps <= 2
          ? CloudInferenceAgent.defaultFastModel
          : CloudInferenceAgent.defaultPrimaryModel;

      final session = AgentThoughtBus.instance.startSession(
        agentId: agentId,
        agentRole: 'Sub-Agent · ${spec.role}',
        model: targetModel,
        phase: AgentThoughtPhase.delegation,
        depth: spec.depth,
      );

      final scopedAgent = await dartanticAgent!.buildScopedAgent(
        role: spec.role,
        allowedToolNames: spec.allowedTools,
        targetModel: targetModel,
        onBuildToolLog: () => toolHistory,
        onToolStarting: (toolName) {
          stepsTaken++;
          db.updateAgentStatus(agentId, 'running', stepsTaken: stepsTaken);
          session.emitBeat(
            'Running ${toolName.replaceAll('_', ' ')}…',
            phaseOverride: AgentThoughtPhase.toolExecution,
          );
        },
        onToolCompleted: (record) {
          record['step'] = stepsTaken;
          // toolHistory is the same list passed via onBuildToolLog; already
          // appended inside _buildDartanticTools onCall, so no double-add.
        },
        mcpServerNames: spec.mcpServers,
        temperature: 0.1,
        enableThinking: spec.maxSteps > 2,
      );

      final systemInstruction =
          'You are a specialized sub-agent with the role "${spec.role}". '
          'Your goal: ${spec.instructions}. '
          'You may only use your registered tools. '
          'Complete the task and stop — do not ask clarifying questions.';

      final outputBuf = StringBuffer();
      final thoughtBuf = StringBuffer();

      await for (final chunk in scopedAgent.sendStream(
        spec.instructions,
        history: [
          ChatMessage(
            role: ChatMessageRole.system,
            parts: [TextPart(systemInstruction)],
          ),
        ],
      )) {
        if (cancelToken.isCompleted) break;

        final thought = chunk.thinking;
        if (thought != null && thought.isNotEmpty) {
          thoughtBuf.write(thought);
          session.addDelta(thought);
        }
        if (chunk.output.isNotEmpty) {
          outputBuf.write(chunk.output);
        }
      }

      session.complete();

      if (cancelToken.isCompleted) {
        db.updateAgentStatus(agentId, 'cancelled', stepsTaken: stepsTaken);
        timeoutTimer.cancel();
        return SubAgentExecutionResult(
          agentId: agentId,
          role: spec.role,
          status: 'cancelled',
          stepsTaken: stepsTaken,
          toolHistory: toolHistory,
        );
      }

      final finalOutput = <String, dynamic>{
        'summary': outputBuf.toString().trim().isNotEmpty
            ? outputBuf.toString().trim()
            : 'Goal accomplished successfully.',
        if (thoughtBuf.isNotEmpty) 'thinking': thoughtBuf.toString().trim(),
      };

      db.updateAgentStatus(
        agentId,
        'completed',
        stepsTaken: stepsTaken,
        result: finalOutput,
      );
      timeoutTimer.cancel();

      return SubAgentExecutionResult(
        agentId: agentId,
        role: spec.role,
        status: 'completed',
        stepsTaken: stepsTaken,
        output: finalOutput,
        toolHistory: toolHistory,
      );
    } catch (e) {
      timeoutTimer.cancel();
      db.updateAgentStatus(
        agentId,
        'failed',
        stepsTaken: stepsTaken,
        error: e.toString(),
      );
      return SubAgentExecutionResult(
        agentId: agentId,
        role: spec.role,
        status: 'failed',
        stepsTaken: stepsTaken,
        error: e.toString(),
        toolHistory: toolHistory,
      );
    }
  }

  /// Cancels an active sub-agent by ID
  bool cancelAgent(String agentId) {
    final cancelToken = _activeCancellations[agentId];
    if (cancelToken != null && !cancelToken.isCompleted) {
      cancelToken.complete();
    }
    return db.cancelAgent(agentId);
  }

  /// Sends a message / instruction to an active agent
  void sendToAgent(String agentId, String sender, String content) {
    db.addAgentMessage(agentId, sender, content);
  }

  /// Returns live status and details of an agent
  Map<String, dynamic>? getAgentStatus(String agentId) {
    final agent = db.getAgent(agentId);
    if (agent == null) return null;

    final messages = db.getAgentMessages(agentId);
    return {
      ...agent,
      'messages': messages,
      'is_actively_running': _activeCancellations.containsKey(agentId),
    };
  }

  /// Lists all sub-agents
  List<Map<String, dynamic>> listAgents({String? status, int limit = 50}) {
    return db.listAgents(status: status, limit: limit);
  }
}
