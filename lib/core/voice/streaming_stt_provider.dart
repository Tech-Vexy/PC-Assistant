import 'dart:async';
import 'dart:typed_data';

/// Kinds of events emitted by a [StreamingSttProvider].
enum SttEventKind {
  /// User started speaking (provider VAD/speech-start signal).
  speechStarted,

  /// Interim (non-final) transcript hypothesis.
  interim,

  /// Finalized utterance transcript — the brain should consume this.
  finalTranscript,

  /// Provider considers the utterance complete (may follow the final
  /// transcript; useful for endpointing without waiting for the next turn).
  utteranceEnd,

  /// Provider-level failure; the session may continue or be restarted.
  error,

  /// The underlying transport closed.
  closed,
}

class SttEvent {
  final SttEventKind kind;
  final String transcript;

  const SttEvent(this.kind, [this.transcript = '']);
}

/// Transport-agnostic streaming speech-to-text provider (OpenClaw LiveTalk
/// "transcription" role). Implementations stream 24 kHz PCM16 mono mic audio
/// and emit interim/final transcript events.
abstract class StreamingSttProvider {
  /// Broadcast stream of STT events. Multiple listeners allowed.
  Stream<SttEvent> get events;

  /// Whether the provider transport is currently connected.
  bool get isConnected;

  /// Opens the provider session. Idempotent — safe to call when connected.
  Future<void> connect();

  /// Feeds one chunk of 24 kHz PCM16 mono audio.
  void addAudio(Uint8List chunk);

  /// Closes the provider session and releases the transport.
  Future<void> close();
}
