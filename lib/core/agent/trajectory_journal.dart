import '../database/local_database.dart';

/// Persists agent trajectories — the full record of a cloud inference turn:
/// the prompt, streamed Chain-of-Thought deltas, text output, tool calls,
/// tool results, and terminal status.
///
/// Backed by the `agent_runs` / `agent_run_events` tables in
/// [LocalDatabase]. Events are ordered by a per-run sequence number so a
/// run can be replayed or exported for debugging and evaluation.
class TrajectoryJournal {
  final LocalDatabase db;

  /// Payloads are truncated to keep the journal bounded — full tool
  /// arguments/results can be large (screen captures, file dumps).
  static const int maxPayloadChars = 8192;
  static const int maxPromptChars = 4000;

  TrajectoryJournal({required this.db});

  /// Starts a new run record and returns its id, or `''` when the write
  /// fails — journaling is best-effort and must never break inference.
  String beginRun({
    required String agentId,
    String role = '',
    String model = '',
    String prompt = '',
  }) {
    try {
      final runId =
          'run_${DateTime.now().microsecondsSinceEpoch}_${agentId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')}';
      db.saveAgentRun(
        runId: runId,
        agentId: agentId,
        role: role,
        model: model,
        prompt: _truncate(prompt, maxPromptChars),
      );
      return runId;
    } catch (_) {
      return '';
    }
  }

  /// Appends an event to [runId]. [kind] is a free-form label such as
  /// `thought`, `text`, `tool_call`, `tool_result`, `error`, or `note`.
  /// Sequence numbers are derived from the existing event count.
  void record(
    String runId,
    String kind,
    Map<String, dynamic> payload, {
    int? seq,
  }) {
    if (runId.isEmpty) return;
    try {
      final nextSeq = seq ?? _nextSeq(runId);
      db.appendAgentRunEvent(
        runId: runId,
        seq: nextSeq,
        kind: kind,
        payload: _sanitize(payload),
      );
    } catch (_) {}
  }

  /// Marks [runId] finished with a terminal [status]
  /// ('completed', 'failed', 'cancelled').
  void finishRun(String runId, String status) {
    if (runId.isEmpty) return;
    try {
      db.completeAgentRun(runId, status);
    } catch (_) {}
  }

  /// Convenience: record an event and finish the run in one call.
  void finish(
    String runId,
    String status, {
    String? kind,
    Map<String, dynamic> payload = const {},
  }) {
    if (kind != null) {
      record(runId, kind, payload);
    }
    finishRun(runId, status);
  }

  /// Returns the run plus its ordered, decoded events.
  Map<String, dynamic>? getRun(String runId) {
    final run = db.getAgentRun(runId);
    if (run == null) return null;
    return {
      ...run,
      'events': db.getAgentRunEvents(runId),
    };
  }

  /// Lists runs newest-first with optional filters.
  List<Map<String, dynamic>> listRuns({
    String? agentId,
    String? status,
    int limit = 50,
  }) =>
      db.listAgentRuns(agentId: agentId, status: status, limit: limit);

  /// Case-insensitive substring search across run prompts, agent ids,
  /// and (when [includeEvents]) event payloads. Returns run summaries
  /// newest-first, capped at [limit].
  List<Map<String, dynamic>> searchRuns({
    required String query,
    bool includeEvents = true,
    int limit = 20,
  }) {
    final q = query.trim();
    if (q.isEmpty) return [];
    try {
      final eventClause = includeEvents
          ? ''' OR EXISTS (
               SELECT 1 FROM agent_run_events e
               WHERE e.run_id = agent_runs.id
                 AND instr(lower(e.payload_json), lower(?)) > 0
             )'''
          : '';
      final rows = db.rawSelect('''
        SELECT * FROM agent_runs
        WHERE instr(lower(prompt), lower(?)) > 0
           OR instr(lower(agent_id), lower(?)) > 0
           $eventClause
        ORDER BY created_at DESC LIMIT ?
      ''', [
        q,
        q,
        if (includeEvents) q,
        limit,
      ]);
      return rows;
    } catch (_) {
      return [];
    }
  }

  /// Deletes runs older than [olderThanMs] (epoch ms). Returns count removed.
  int prune({required int olderThanMs}) =>
      db.pruneAgentRuns(olderThan: olderThanMs);

  int _nextSeq(String runId) {
    final rows = db.rawSelect(
      'SELECT COALESCE(MAX(seq), -1) + 1 AS next_seq '
      'FROM agent_run_events WHERE run_id = ?',
      [runId],
    );
    return (rows.first['next_seq'] as num?)?.toInt() ?? 0;
  }

  static String _truncate(String value, int max) =>
      value.length > max ? '${value.substring(0, max)}…' : value;

  /// Bounds string values inside [payload] so a single event cannot blow up
  /// the journal. Non-string values pass through unchanged.
  static Map<String, dynamic> _sanitize(Map<String, dynamic> payload) {
    final out = <String, dynamic>{};
    for (final entry in payload.entries) {
      final v = entry.value;
      if (v is String) {
        out[entry.key] = _truncate(v, maxPayloadChars);
      } else {
        out[entry.key] = v;
      }
    }
    return out;
  }
}
