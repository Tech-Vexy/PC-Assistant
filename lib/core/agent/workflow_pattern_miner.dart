import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../database/local_database.dart';
import '../workflow/workflow_manager.dart';

/// A workflow auto-saved by [WorkflowPatternMiner].
class MinedWorkflow {
  final String name;
  final String description;
  final int occurrences;
  final List<Map<String, dynamic>> steps;

  const MinedWorkflow({
    required this.name,
    required this.description,
    required this.occurrences,
    required this.steps,
  });
}

/// Detects tool-call sequences that repeat across completed agent runs and
/// automatically persists them as Hermes workflow skills.
///
/// This is the harness-style "learn from experience" loop: every completed
/// `streamPrompt` turn is journaled by [TrajectoryJournal] as `tool_call`
/// events; when the same normalized sequence appears in at least
/// [minOccurrences] distinct completed runs, the sequence is saved through
/// [HermesWorkflowManager.saveSkill] so it lands in both `workflow_skills`
/// (progressive disclosure, version ledger) and `workflows` (executable via
/// `run_workflow`). Mined signatures are recorded in
/// `mined_workflow_patterns` so each pattern is evaluated exactly once —
/// deleting the saved workflow does not cause it to be resurrected.
class WorkflowPatternMiner {
  final LocalDatabase db;

  /// Distinct completed runs required before a sequence is saved.
  final int minOccurrences;

  /// Minimum non-meta tool calls in a sequence to be worth saving.
  final int minSteps;

  /// How many recent completed runs to scan per [mine] call.
  final int scanLimit;

  /// Cap on workflows saved per [mine] call to avoid save bursts.
  final int maxSavesPerRun;

  const WorkflowPatternMiner({
    required this.db,
    this.minOccurrences = 3,
    this.minSteps = 2,
    this.scanLimit = 40,
    this.maxSavesPerRun = 2,
  });

  /// Meta/introspection tools that are excluded from mined sequences — they
  /// are bookkeeping rather than part of the user's routine, and their
  /// arguments (queries, run ids) vary too much to form stable signatures.
  static const Set<String> metaTools = {
    'remember',
    'recall',
    'forget',
    'forget_topic',
    'save_memory',
    'search_memories',
    'list_memories',
    'memory_summary',
    'get_agent_run',
    'list_agent_runs',
    'search_agent_runs',
    'get_agent_guardrails',
    'undo_last',
    'save_workflow',
    'save_workflow_skill',
    'patch_workflow_skill',
    'view_workflow_skill',
    'list_workflow_skills',
    'rollback_workflow_skill',
    'delete_workflow',
    'schedule_workflow',
    'cancel_scheduled_workflow',
    'list_scheduled_workflows',
    'list_workflows',
    'run_workflow',
    'generate_skill',
    'learn_skill',
    'plan_task',
    'execute_plan',
    'list_plans',
    'create_mission',
    'list_missions',
    'get_mission',
    'advance_mission',
    'pause_mission',
    'resume_mission',
    'cancel_mission',
    'delete_mission',
    'spawn_agent',
    'list_agents',
    'agent_status',
    'cancel_agent',
    'send_to_agent',
    'register_mcp_server',
    'unregister_mcp_server',
    'list_mcp_servers',
    'get_device_context',
    'list_capabilities',
    'query_inventory',
    'sync_memories',
    'sync_workflows',
  };

  static const Set<String> _badStatuses = {
    'error',
    'blocked',
    'denied',
    'policy_blocked',
    'device_locked',
  };

  /// Scans recent completed runs and saves newly-detected repeated patterns.
  /// Returns the workflows saved by this call (empty when nothing qualified).
  Future<List<MinedWorkflow>> mine() async {
    if (!db.isInitialized) return const [];

    final runs = db.listAgentRuns(status: 'completed', limit: scanLimit);
    // Runs arrive newest-first; iterate oldest-first so the "latest prompt"
    // used for naming/description is the most recent occurrence.
    final ordered = runs.reversed.toList();

    final patterns = <String, _Pattern>{};
    for (final run in ordered) {
      final steps = _extractSteps(run);
      if (steps == null || steps.length < minSteps) continue;
      final sig = signatureOf(steps);
      patterns.putIfAbsent(sig, () => _Pattern()).add(run, steps);
    }

    // Rank candidates by occurrence count, then recency.
    final candidates =
        patterns.values.where((p) => p.runIds.length >= minOccurrences).toList()
          ..sort((a, b) {
            final c = b.runIds.length.compareTo(a.runIds.length);
            if (c != 0) return c;
            return (b.latestCreatedAt ?? 0).compareTo(a.latestCreatedAt ?? 0);
          });

    final saved = <MinedWorkflow>[];
    for (final pattern in candidates) {
      if (saved.length >= maxSavesPerRun) break;
      if (db.isWorkflowPatternMined(pattern.signature)) continue;

      if (_matchesExistingWorkflow(pattern.steps)) {
        db.recordMinedWorkflowPattern(
          signature: pattern.signature,
          workflowName: '',
          occurrences: pattern.runIds.length,
        );
        continue;
      }

      final name = _uniqueName(pattern);
      final occurrences = pattern.runIds.length;
      final description = _description(pattern);
      final markdown = _markdown(name, description, occurrences, pattern);

      final result = HermesWorkflowManager(db).saveSkill(
        name: name,
        description: description,
        markdownContent: markdown,
        steps: pattern.steps,
        tags: const ['auto-learned'],
        changeSummary: 'Auto-learned from $occurrences repeated executions',
      );

      final status = result['status']?.toString();
      if (status == 'saved') {
        db.recordMinedWorkflowPattern(
          signature: pattern.signature,
          workflowName: name,
          occurrences: occurrences,
        );
        saved.add(
          MinedWorkflow(
            name: name,
            description: description,
            occurrences: occurrences,
            steps: pattern.steps,
          ),
        );
      } else {
        // Guard-blocked or otherwise rejected — record anyway so the
        // pattern is not retried on every mine.
        db.recordMinedWorkflowPattern(
          signature: pattern.signature,
          workflowName: '',
          occurrences: occurrences,
        );
      }
    }

    return saved;
  }

  /// Extracts the normalized `[{tool, args}]` sequence from a run's
  /// `tool_call` events. Returns null when the run had a failed/blocked
  /// tool result — partial or broken sequences are not worth learning.
  List<Map<String, dynamic>>? _extractSteps(Map<String, dynamic> run) {
    final runId = run['id']?.toString() ?? '';
    if (runId.isEmpty) return null;

    final events = db.getAgentRunEvents(runId);
    final steps = <Map<String, dynamic>>[];
    var sawToolCall = false;

    for (final event in events) {
      if (event['kind'] != 'tool_call') continue;
      final payload = event['payload'];
      if (payload is! Map) continue;
      final map = Map<String, dynamic>.from(payload);
      final tool = map['tool']?.toString() ?? '';
      if (tool.isEmpty || metaTools.contains(tool)) continue;

      final result = map['result'];
      if (result is Map) {
        final res = Map<String, dynamic>.from(result);
        final status = res['status']?.toString();
        if (res.containsKey('error') ||
            (status != null && _badStatuses.contains(status))) {
          return null;
        }
      }

      sawToolCall = true;
      steps.add({'tool': tool, 'args': _plainJson(map['args'])});
    }

    return sawToolCall ? steps : null;
  }

  /// Stable fingerprint of a step sequence — canonical JSON (recursively
  /// key-sorted) hashed with SHA-256 so ordering and formatting never
  /// affect matching.
  static String signatureOf(List<Map<String, dynamic>> steps) {
    return sha256
        .convert(utf8.encode(_canonicalJson(_normalizeSteps(steps))))
        .toString();
  }

  static List<Map<String, dynamic>> _normalizeSteps(
    List<Map<String, dynamic>> steps,
  ) {
    return steps
        .map(
          (s) => {
            'tool': s['tool']?.toString() ?? '',
            'args': s['args'] is Map
                ? Map<String, dynamic>.from(s['args'] as Map)
                : <String, dynamic>{},
          },
        )
        .toList();
  }

  static String _canonicalJson(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      final entries = keys
          .map((k) => '${jsonEncode(k)}:${_canonicalJson(value[k])}')
          .join(',');
      return '{$entries}';
    }
    if (value is List) {
      return '[${value.map(_canonicalJson).join(',')}]';
    }
    return jsonEncode(value);
  }

  /// True when an existing workflow already encodes this exact sequence.
  bool _matchesExistingWorkflow(List<Map<String, dynamic>> steps) {
    final sig = signatureOf(steps);
    for (final wf in db.listWorkflows()) {
      final existing = (wf['steps'] as List<dynamic>? ?? [])
          .whereType<Map>()
          .map((s) => Map<String, dynamic>.from(s))
          .where((s) => (s['tool']?.toString() ?? '').isNotEmpty)
          .toList();
      if (existing.isNotEmpty && signatureOf(existing) == sig) return true;
    }
    return false;
  }

  String _uniqueName(_Pattern pattern) {
    final prompt = pattern.latestPrompt ?? '';
    final words = prompt
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.length > 2)
        .take(5)
        .join('_');
    var base = 'auto_${words.isEmpty ? 'routine' : words}';
    base = base.replaceAll(RegExp(r'_+'), '_').replaceAll(RegExp(r'^_|_$'), '');
    if (base.length > 40) base = base.substring(0, 40);

    var name = base;
    var i = 2;
    while (db.getWorkflow(name) != null || db.getWorkflowSkill(name) != null) {
      name = '${base}_$i';
      i++;
    }
    return name;
  }

  String _description(_Pattern pattern) {
    final prompt = (pattern.latestPrompt ?? '').trim();
    final snippet = prompt.length > 90 ? '${prompt.substring(0, 90)}…' : prompt;
    final seen = pattern.runIds.length;
    if (snippet.isEmpty) {
      return 'Auto-learned routine ($seen×): ${_toolChain(pattern.steps)}';
    }
    return 'Auto-learned routine ($seen×): "$snippet"';
  }

  String _toolChain(List<Map<String, dynamic>> steps) {
    return steps.map((s) => s['tool']).join(' → ');
  }

  String _markdown(
    String name,
    String description,
    int occurrences,
    _Pattern pattern,
  ) {
    final buffer = StringBuffer()
      ..writeln('# $name')
      ..writeln()
      ..writeln(
        '> Auto-learned routine — saved automatically after the same sequence '
        'of actions was repeated $occurrences times.',
      )
      ..writeln()
      ..writeln('## Steps')
      ..writeln();
    for (var i = 0; i < pattern.steps.length; i++) {
      final step = pattern.steps[i];
      final argsJson = _canonicalJson(step['args']);
      final shortArgs = argsJson.length > 120
          ? '${argsJson.substring(0, 120)}…'
          : argsJson;
      buffer.writeln('${i + 1}. `${step['tool']}` — `$shortArgs`');
    }
    buffer.writeln();
    final prompt = (pattern.latestPrompt ?? '').trim();
    if (prompt.isNotEmpty) {
      buffer
        ..writeln('## Trigger')
        ..writeln()
        ..writeln('> "$prompt"')
        ..writeln();
    }
    return buffer.toString();
  }

  /// Coerces journaled args into plain JSON values (defensive — they are
  /// already decoded JSON, but this guards against exotic payloads).
  static Object? _plainJson(Object? value) {
    try {
      return jsonDecode(jsonEncode(value));
    } catch (_) {
      return <String, dynamic>{};
    }
  }
}

class _Pattern {
  final Set<String> runIds = {};
  List<Map<String, dynamic>> steps = const [];
  String? latestPrompt;
  int? latestCreatedAt;
  String signature = '';

  void add(Map<String, dynamic> run, List<Map<String, dynamic>> runSteps) {
    runIds.add(run['id']?.toString() ?? '');
    steps = runSteps;
    latestPrompt = run['prompt']?.toString();
    final created = run['created_at'];
    latestCreatedAt = created is int ? created : null;
    signature = WorkflowPatternMiner.signatureOf(runSteps);
  }
}
