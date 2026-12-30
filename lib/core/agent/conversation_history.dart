/// Conversation history support for cloud inference turns.
///
/// Formalizes the session-history pattern used by agent harnesses
/// (OpenClaw sessions, Hermes conversations, Claude-style transcripts)
/// on top of this project's persisted `conversation_messages` table:
/// recent turns are replayed to the model under a bounded budget so
/// follow-ups ("yes", "do it", "what about the second one") keep context
/// without unbounded prompt growth.
library;

/// A single prior turn replayed to the model.
class AgentHistoryTurn {
  /// `user`, `assistant`, or `system`.
  final String role;
  final String text;

  const AgentHistoryTurn({required this.role, required this.text});
}

/// Builds a budgeted, provider-safe history from persisted conversation
/// rows (`{role, content}` maps, oldest first).
///
/// Rules:
/// - Empty/whitespace contents are dropped.
/// - Unknown roles are treated as `user`.
/// - Consecutive same-role turns are merged (providers expect strict
///   alternation on some backends).
/// - The newest [maxMessages] turns are kept, then trimmed from the
///   oldest end until the total text fits [maxChars].
List<AgentHistoryTurn> budgetConversationHistory(
  Iterable<Map<String, dynamic>> rows, {
  int maxMessages = 20,
  int maxChars = 12000,
}) {
  final turns = <AgentHistoryTurn>[];
  for (final row in rows) {
    final content = row['content']?.toString().trim() ?? '';
    if (content.isEmpty) continue;
    var role = row['role']?.toString().toLowerCase() ?? 'user';
    if (role != 'user' && role != 'assistant' && role != 'system') {
      role = 'user';
    }
    turns.add(AgentHistoryTurn(role: role, text: content));
  }
  if (turns.isEmpty) return const [];

  // Keep only the newest window, then enforce the character budget by
  // dropping oldest turns first.
  var window = turns.length > maxMessages
      ? turns.sublist(turns.length - maxMessages)
      : List<AgentHistoryTurn>.of(turns);

  int totalChars() =>
      window.fold(0, (sum, t) => sum + t.text.length);

  while (window.length > 1 && totalChars() > maxChars) {
    window = window.sublist(1);
  }
  // A single oversized turn is truncated rather than dropped entirely —
  // the most recent context is usually the most relevant.
  if (window.isNotEmpty && totalChars() > maxChars) {
    final last = window.last;
    window = <AgentHistoryTurn>[
      ...window.sublist(0, window.length - 1),
      AgentHistoryTurn(
        role: last.role,
        text: last.text.substring(0, maxChars),
      ),
    ];
  }

  // Coalesce consecutive same-role turns for strict-alternation providers.
  final merged = <AgentHistoryTurn>[];
  for (final turn in window) {
    if (merged.isNotEmpty && merged.last.role == turn.role) {
      final prev = merged.removeLast();
      merged.add(
        AgentHistoryTurn(role: prev.role, text: '${prev.text}\n\n${turn.text}'),
      );
    } else {
      merged.add(turn);
    }
  }
  return merged;
}
