import 'dart:async';

import '../audio/audio_playback_service.dart';
import '../audio/audio_recording_service.dart';
import 'streaming_stt_provider.dart';
import 'streaming_tts_provider.dart';
import 'voice_session_controller.dart';

/// LiveTalk-style voice pipeline (OpenClaw `stt-tts` mode): the device owns
/// mic capture and speaker playback while cloud providers handle streaming
/// STT (Deepgram) and streaming TTS (Cartesia / ElevenLabs). A
/// [VoiceSessionController] owns turn state; the agent brain stays outside —
/// final utterances surface on [utterances] and replies go through [speak].
///
/// ```dart
/// final pipeline = VoicePipeline(
///   stt: DeepgramSttProvider(apiKey: key),
///   tts: ElevenLabsTtsProvider(apiKey: key, voiceId: voice),
///   recorder: AudioRecordingService(),
///   playback: AudioPlaybackService(androidBridge: bridge),
/// );
/// pipeline.utterances.listen((text) => agent.chat(text));
/// await pipeline.start();
/// ```
class VoicePipeline {
  final StreamingSttProvider stt;

  /// Optional cloud TTS. When null the session still captures/STTs; the
  /// caller falls back to device TTS or another speaker path.
  final StreamingTtsProvider? tts;
  final AudioRecordingService recorder;
  final AudioPlaybackService playback;
  final VoiceSessionController controller;

  /// Final user utterances ready for the agent brain.
  final StreamController<String> _utterances =
      StreamController<String>.broadcast();
  Stream<String> get utterances => _utterances.stream;

  StreamSubscription<SttEvent>? _sttSub;
  bool _running = false;
  bool _speaking = false;
  int _speakEpoch = 0;

  /// Invoked for every PCM chunk handed to the speaker (UI metering).
  void Function()? onPlaybackChunk;

  /// Invoked when user speech activity starts/stops (VAD).
  void Function(bool isSpeaking)? onUserSpeech;

  /// Invoked with the mic RMS level (0..1) on every captured chunk —
  /// drives real level meters in the UI.
  void Function(double rms)? onMicLevel;

  /// Invoked with each sentence chunk right before it is synthesized —
  /// powers the "currently speaking" live caption.
  void Function(String text)? onSpeakChunk;

  bool _muted = false;

  /// When true, mic audio is not forwarded to STT (capture keeps running
  /// so unmuting is instant). Barge-in is suppressed while muted.
  bool get muted => _muted;
  set muted(bool value) => _muted = value;

  VoicePipeline({
    required this.stt,
    this.tts,
    required this.recorder,
    required this.playback,
    VoiceSessionController? controller,
  }) : controller = controller ?? VoiceSessionController();

  bool get isRunning => _running;

  /// Opens the STT transport and starts streaming mic audio through the VAD.
  /// VAD-gated chunks go to [stt.addAudio]; speech during assistant playback
  /// triggers a barge-in flush.
  Future<bool> start() async {
    if (_running) return true;
    try {
      await stt.connect();
    } catch (e) {
      controller.transition(
        VoiceSessionState.idle,
        error: 'STT connect failed: $e',
      );
      return false;
    }

    _sttSub = stt.events.listen(_onSttEvent);

    bool ok;
    try {
      ok = await recorder.startStreaming(
        onAudioChunk: (chunk) {
          if (_running && !_muted) stt.addAudio(chunk);
        },
        onBargeIn: () {
          if (_speaking && !_muted) unawaited(interruptSpeaking());
        },
        onSpeechStatusChanged: (isSpeaking, rms) {
          onUserSpeech?.call(isSpeaking && !_muted);
          onMicLevel?.call(_muted ? 0 : rms);
        },
      );
    } catch (_) {
      ok = false;
    }
    if (!ok) {
      await _sttSub?.cancel();
      _sttSub = null;
      await stt.close();
      return false;
    }

    _running = true;
    controller.transition(VoiceSessionState.listening);
    return true;
  }

  void _onSttEvent(SttEvent event) {
    switch (event.kind) {
      case SttEventKind.interim:
        controller.transition(
          VoiceSessionState.listening,
          partial: event.transcript,
        );
        return;
      case SttEventKind.finalTranscript:
        final text = event.transcript.trim();
        if (text.isEmpty) return;
        controller.transition(
          VoiceSessionState.listening,
          transcript: text,
        );
        if (!_utterances.isClosed) _utterances.add(text);
        return;
      case SttEventKind.error:
        controller.transition(
          controller.state,
          error: event.transcript,
        );
        return;
      case SttEventKind.speechStarted:
      case SttEventKind.utteranceEnd:
      case SttEventKind.closed:
        return;
    }
  }

  /// Marks the turn as thinking (agent working) — call when a final
  /// utterance is dispatched to the brain.
  void markThinking() {
    if (_running) controller.transition(VoiceSessionState.thinking);
  }

  /// Speaks [text] through the TTS provider, streaming PCM chunks to the
  /// speaker sentence-by-sentence. Resolves when playback drains or the
  /// session is interrupted; the session returns to `listening`.
  Future<void> speak(String text) async {
    if (!_running) return;
    final tts = this.tts;
    if (tts == null || text.trim().isEmpty) {
      // No cloud TTS (device/standalone path handles speech) or nothing to
      // say — return the turn to listening instead of sticking in thinking.
      controller.resumeListening();
      return;
    }
    final epoch = ++_speakEpoch;
    _speaking = true;
    controller.transition(VoiceSessionState.speaking);
    recorder.notifyPlaybackStarted();
    try {
      for (final chunk in splitSpeechChunks(text)) {
        if (epoch != _speakEpoch || !_running) return;
        onSpeakChunk?.call(chunk);
        await for (final pcm in tts.synthesize(chunk)) {
          if (epoch != _speakEpoch || !_running) return;
          onPlaybackChunk?.call();
          await playback.playChunk(pcm);
        }
      }
    } catch (_) {
      // TTS failures are non-fatal — the reply still lands in chat.
    } finally {
      if (epoch == _speakEpoch) {
        recorder.notifyPlaybackEnded();
        _speaking = false;
        if (_running) controller.resumeListening();
      }
    }
  }

  /// Barge-in / manual interrupt: flushes the speaker and aborts any
  /// in-flight synthesis. The session stays in `listening`.
  Future<void> interruptSpeaking() async {
    _speakEpoch++;
    _speaking = false;
    await playback.flush();
    recorder.notifyPlaybackEnded();
    if (_running) controller.resumeListening();
  }

  /// Stops capture, closes STT/TTS transports, and returns to idle.
  Future<void> stop() async {
    if (!_running && !_speaking) {
      _running = false;
      return;
    }
    _running = false;
    _speakEpoch++;
    await _sttSub?.cancel();
    _sttSub = null;
    await recorder.stopStreaming();
    await stt.close();
    await tts?.close();
    await playback.flush();
    recorder.notifyPlaybackEnded();
    controller.transition(VoiceSessionState.idle);
  }

  Future<void> dispose() async {
    await stop();
    await _utterances.close();
    controller.dispose();
  }
}
