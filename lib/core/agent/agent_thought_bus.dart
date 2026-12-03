import 'dart:async';

/// High-level cognitive phase of an agent emitting Chain-of-Thought (CoT).
enum AgentThoughtPhase {
  reasoning,
  planning,
  computerUse,
  toolExecution,
  delegation,
  completed,
}

/// A structured Chain-of-Thought event emitted by any thinking agent in Zen
/// (`gemini-4-hydrogen`, `gemini-3.8-flash`, `gemini-3.8-live`, `SubAgent`,
/// or `DeviceAppOperator`).
class AgentThoughtEvent {
  final String id;
  final String sessionId;
  final String agentId;
  final String agentRole;
  final String model;
  final AgentThoughtPhase phase;
  final String rawDelta;
  final String accumulatedThought;
  final String? spokenBeat;
  final int depth;
  final bool isDone;
  final DateTime timestamp;

  const AgentThoughtEvent({
    required this.id,
    required this.sessionId,
    required this.agentId,
    required this.agentRole,
    required this.model,
    this.phase = AgentThoughtPhase.reasoning,
    this.rawDelta = '',
    this.accumulatedThought = '',
    this.spokenBeat,
    this.depth = 0,
    this.isDone = false,
    required this.timestamp,
  });
}

/// Cleans raw Gemini `thought: true` / `ThinkingPart` Markdown traces into
/// concise, natural 1-sentence conversational beats suitable for Gemini Live
/// voice narration and live status tickers.
class ThoughtCondenser {
  static final RegExp _boldHeading = RegExp(r'\*\*([^*]{3,90})\*\*');
  static final RegExp _codeFence = RegExp(r'```[\s\S]*?```');
  static final RegExp _inlineCode = RegExp(r'`([^`]+)`');
  static final RegExp _jsonBlob = RegExp(r'\{[^{}]{12,}\}');
  static final RegExp _metaPrefix = RegExp(
    r'^(thinking process:?|thinking with [^\n.:]+[.:]?|thought:?)\s*',
    caseSensitive: false,
  );
  static final RegExp _sentenceBoundary = RegExp(r'(?<=[.!?])\s+|\n+');

  /// Strips Markdown formatting, JSON blobs, and meta headers from raw CoT.
  static String cleanForDisplay(String raw) {
    var s = raw.replaceAll(_codeFence, ' ');
    s = s.replaceAll(_metaPrefix, '');
    s = s.replaceAllMapped(_boldHeading, (m) => '${m.group(1)}: ');
    s = s.replaceAllMapped(_inlineCode, (m) => m.group(1) ?? '');
    s = s.replaceAll(RegExp(r'[#*_>]+'), '');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  /// Extracts a concise, natural spoken sentence from an accumulated buffer,
  /// or returns `null` until enough coherent words have arrived.
  static ({String? beat, String remainder}) extractNextBeat(
    String buffer, {
    bool flushAll = false,
  }) {
    final trimmed = buffer.trimLeft();
    if (trimmed.isEmpty) {
      return (beat: null, remainder: '');
    }

    // 1. Prefer Gemini's bold section headlines (**Inspecting Active Window**)
    final headingMatch = _boldHeading.firstMatch(trimmed);
    if (headingMatch != null && headingMatch.start < 24) {
      final afterHeading = trimmed.substring(headingMatch.end);
      if (afterHeading.contains('\n') ||
          afterHeading.length > 36 ||
          flushAll) {
        final rawTitle = (headingMatch.group(1) ?? '').trim();
        final nextBreak = _sentenceBoundary.firstMatch(afterHeading);
        String detail = '';
        String rest = afterHeading;
        if (nextBreak != null) {
          detail = afterHeading.substring(0, nextBreak.start).trim();
          rest = afterHeading.substring(nextBreak.end);
        } else if (flushAll) {
          detail = afterHeading.trim();
          rest = '';
        }
        final combined = detail.isNotEmpty && detail.length <= 110
            ? '$rawTitle — $detail'
            : rawTitle;
        final cleaned = _sanitizeSpokenSentence(combined);
        if (_isSpeakable(cleaned)) {
          return (beat: cleaned, remainder: rest);
        }
      }
    }

    // 2. Otherwise split on sentence or paragraph boundary
    final match = _sentenceBoundary.firstMatch(trimmed);
    if (match != null) {
      final candidate = trimmed.substring(0, match.start).trim();
      final rest = trimmed.substring(match.end);
      final cleaned = _sanitizeSpokenSentence(candidate);
      if (_isSpeakable(cleaned)) {
        return (beat: cleaned, remainder: rest);
      }
      return (beat: null, remainder: rest);
    }

    if (flushAll && trimmed.length >= 14) {
      final cleaned = _sanitizeSpokenSentence(trimmed);
      if (_isSpeakable(cleaned)) {
        return (beat: cleaned, remainder: '');
      }
    }

    // Prevent unbounded growth on punctuation-free streams
    if (trimmed.length > 180) {
      final cut = trimmed.lastIndexOf(' ', 140);
      final idx = cut > 40 ? cut : 140;
      final candidate = trimmed.substring(0, idx);
      final rest = trimmed.substring(idx);
      final cleaned = _sanitizeSpokenSentence(candidate);
      return (
        beat: _isSpeakable(cleaned) ? cleaned : null,
        remainder: rest,
      );
    }

    return (beat: null, remainder: buffer);
  }

  static String _sanitizeSpokenSentence(String input) {
    var s = input.replaceAll(_codeFence, '');
    s = s.replaceAll(_jsonBlob, '');
    s = s.replaceAll(_metaPrefix, '');
    s = s.replaceAllMapped(_boldHeading, (m) => m.group(1) ?? '');
    s = s.replaceAllMapped(_inlineCode, (m) => m.group(1) ?? '');
    s = s.replaceAll(RegExp(r'[#*_>`~\[\]]+'), '');
    // Humanize common snake_case tool names if mentioned in thoughts
    s = s.replaceAllMapped(
      RegExp(r'\b([a-z]+_[a-z0-9_]+)\b'),
      (m) => (m.group(1) ?? '').replaceAll('_', ' '),
    );
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (s.length > 140) {
      final cut = s.lastIndexOf(' ', 135);
      s = '${s.substring(0, cut > 50 ? cut : 135).trim()}…';
    }
    return s;
  }

  static bool _isSpeakable(String s) {
    if (s.length < 10) return false;
    final words = s.split(' ').where((w) => w.length >= 2).length;
    return words >= 3;
  }
}

/// Active scoped reasoning session for a single agent turn.
class ThoughtSession {
  final AgentThoughtBus _bus;
  final String sessionId;
  final String agentId;
  final String agentRole;
  final String model;
  final AgentThoughtPhase phase;
  final int depth;
  final bool silent;

  final StringBuffer _accumulated = StringBuffer();
  String _pendingBuffer = '';
  String? _lastBeat;
  bool _completed = false;
  int _seq = 0;

  ThoughtSession({
    required AgentThoughtBus bus,
    required this.sessionId,
    required this.agentId,
    required this.agentRole,
    required this.model,
    required this.phase,
    this.depth = 0,
    this.silent = false,
  }) : _bus = bus;

  String get accumulatedThought => _accumulated.toString();

  /// Appends a streamed CoT token chunk (`chunk.thinking` / `thought: true`).
  void addDelta(String delta, {AgentThoughtPhase? phaseOverride}) {
    if (_completed || silent || delta.isEmpty) return;

    _accumulated.write(delta);
    _pendingBuffer += delta;

    String? extractedBeat;
    final res = ThoughtCondenser.extractNextBeat(_pendingBuffer);
    _pendingBuffer = res.remainder;
    if (res.beat != null && res.beat != _lastBeat) {
      _lastBeat = res.beat;
      extractedBeat = res.beat;
    }

    _bus._publish(
      AgentThoughtEvent(
        id: '${sessionId}_${++_seq}',
        sessionId: sessionId,
        agentId: agentId,
        agentRole: agentRole,
        model: model,
        phase: phaseOverride ?? phase,
        rawDelta: delta,
        accumulatedThought: _accumulated.toString(),
        spokenBeat: extractedBeat,
        depth: depth,
        timestamp: DateTime.now(),
      ),
    );
  }

  /// Publishes an explicit operational thought beat (e.g. CUA grounding or
  /// sub-agent step transition).
  void emitBeat(String beat, {AgentThoughtPhase? phaseOverride}) {
    if (_completed || silent || beat.trim().isEmpty) return;
    final clean = ThoughtCondenser.cleanForDisplay(beat);
    if (clean.isEmpty || clean == _lastBeat) return;

    if (_accumulated.isNotEmpty) {
      _accumulated.writeln();
    }
    _accumulated.write(clean);
    _lastBeat = clean;

    _bus._publish(
      AgentThoughtEvent(
        id: '${sessionId}_${++_seq}',
        sessionId: sessionId,
        agentId: agentId,
        agentRole: agentRole,
        model: model,
        phase: phaseOverride ?? phase,
        rawDelta: '$clean\n',
        accumulatedThought: _accumulated.toString(),
        spokenBeat: clean,
        depth: depth,
        timestamp: DateTime.now(),
      ),
    );
  }

  /// Marks this reasoning session complete and flushes any remaining beat.
  void complete() {
    if (_completed) return;
    _completed = true;
    if (silent) return;

    String? finalBeat;
    if (_pendingBuffer.trim().isNotEmpty) {
      final res = ThoughtCondenser.extractNextBeat(
        _pendingBuffer,
        flushAll: true,
      );
      _pendingBuffer = '';
      if (res.beat != null && res.beat != _lastBeat) {
        finalBeat = res.beat;
      }
    }

    _bus._publish(
      AgentThoughtEvent(
        id: '${sessionId}_${++_seq}',
        sessionId: sessionId,
        agentId: agentId,
        agentRole: agentRole,
        model: model,
        phase: AgentThoughtPhase.completed,
        accumulatedThought: _accumulated.toString(),
        spokenBeat: finalBeat,
        depth: depth,
        isDone: true,
        timestamp: DateTime.now(),
      ),
    );
  }
}

/// Central broadcast bus collecting real-time Chain-of-Thought streams from
/// `gemini-4-hydrogen`, `gemini-3.8-flash`, `gemini-3.8-live`, `SubAgent`s,
/// and `DeviceAppOperator`.
class AgentThoughtBus {
  static final AgentThoughtBus instance = AgentThoughtBus();

  final Duration spokenBeatCooldown;
  final _eventController = StreamController<AgentThoughtEvent>.broadcast();
  final _spokenBeatController = StreamController<AgentThoughtEvent>.broadcast();

  DateTime? _lastSpokenAt;
  String? _lastSpokenText;
  int _sessionCounter = 0;

  AgentThoughtBus({
    this.spokenBeatCooldown = const Duration(milliseconds: 2800),
  });

  /// All incremental thought deltas and completion events across agents.
  Stream<AgentThoughtEvent> get stream => _eventController.stream;

  /// Throttled, deduplicated conversational thought beats ready to be voiced
  /// via Gemini Live to keep the conversation alive during reasoning/CUA.
  Stream<AgentThoughtEvent> get spokenBeatStream =>
      _spokenBeatController.stream;

  /// Starts a new scoped [ThoughtSession] for an agent turn.
  ThoughtSession startSession({
    required String agentId,
    required String agentRole,
    required String model,
    AgentThoughtPhase phase = AgentThoughtPhase.reasoning,
    int depth = 0,
    bool silent = false,
  }) {
    final sid =
        'thought_${DateTime.now().millisecondsSinceEpoch}_${++_sessionCounter}';
    return ThoughtSession(
      bus: this,
      sessionId: sid,
      agentId: agentId,
      agentRole: agentRole,
      model: model,
      phase: phase,
      depth: depth,
      silent: silent,
    );
  }

  void _publish(AgentThoughtEvent event) {
    if (_eventController.isClosed) return;
    _eventController.add(event);

    final beat = event.spokenBeat;
    if (beat != null && beat.isNotEmpty && !_spokenBeatController.isClosed) {
      final now = event.timestamp;
      final cooldownElapsed = _lastSpokenAt == null ||
          now.difference(_lastSpokenAt!) >= spokenBeatCooldown;
      if (cooldownElapsed && beat != _lastSpokenText) {
        _lastSpokenAt = now;
        _lastSpokenText = beat;
        _spokenBeatController.add(event);
      }
    }
  }

  /// Resets spoken-beat cooldown state (e.g. when a new user turn begins).
  void resetCooldown() {
    _lastSpokenAt = null;
    _lastSpokenText = null;
  }

  void dispose() {
    _eventController.close();
    _spokenBeatController.close();
  }
}
