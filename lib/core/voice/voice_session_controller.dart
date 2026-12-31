import 'dart:async';

/// Turn states for a live voice session — the client-side equivalent of
/// OpenClaw LiveTalk's `stt-tts` managed-room turn controller: the device
/// owns capture/playback while this controller owns turn state.
enum VoiceSessionState {
  /// Session idle — no capture, no playback.
  idle,

  /// Actively listening for user speech (STT open, mic streaming).
  listening,

  /// A final utterance was delivered; the agent/brain is working.
  thinking,

  /// Assistant audio is being synthesized/spoken.
  speaking,
}

/// One state transition on the voice session bus.
class VoiceSessionEvent {
  final VoiceSessionState state;

  /// Monotonic turn counter — bumped for every new user utterance so stale
  /// async work (late STT finals, interrupted replies) can be rejected.
  final int turnId;

  /// Final user transcript when [state] accompanies a new utterance.
  final String? transcript;

  /// Interim STT text while [state] is [VoiceSessionState.listening].
  final String? partial;

  /// Human-readable failure detail when a provider errors.
  final String? error;

  const VoiceSessionEvent({
    required this.state,
    required this.turnId,
    this.transcript,
    this.partial,
    this.error,
  });
}

/// Owns voice-session turn state and broadcasts transitions. Providers and
/// the pipeline report into it; UI and orchestration subscribe.
class VoiceSessionController {
  final StreamController<VoiceSessionEvent> _events =
      StreamController<VoiceSessionEvent>.broadcast();

  VoiceSessionState _state = VoiceSessionState.idle;
  int _turnId = 0;
  String? _lastPartial;

  VoiceSessionState get state => _state;
  int get turnId => _turnId;
  String? get lastPartial => _lastPartial;
  Stream<VoiceSessionEvent> get events => _events.stream;

  bool get isActive => _state != VoiceSessionState.idle;

  /// Returns true when [turn] still matches the current turn (i.e. no newer
  /// utterance or interruption superseded it).
  bool isCurrentTurn(int turn) => turn == _turnId;

  /// Transitions to [next], emitting an event. [partial] carries interim STT
  /// text; [transcript] marks a completed user utterance (bumps the turn).
  void transition(
    VoiceSessionState next, {
    String? transcript,
    String? partial,
    String? error,
  }) {
    if (transcript != null && transcript.trim().isNotEmpty) {
      _turnId++;
      _lastPartial = null;
    } else if (partial != null) {
      _lastPartial = partial;
    }
    _state = next;
    if (!_events.isClosed) {
      _events.add(
        VoiceSessionEvent(
          state: next,
          turnId: _turnId,
          transcript: transcript,
          partial: partial,
          error: error,
        ),
      );
    }
  }

  /// Marks the session back to listening after a reply finished or was
  /// interrupted. Keeps the same turn so in-flight work can still be
  /// correlated.
  void resumeListening() => transition(VoiceSessionState.listening);

  void dispose() {
    _state = VoiceSessionState.idle;
    if (!_events.isClosed) _events.close();
  }
}
