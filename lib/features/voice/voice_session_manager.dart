import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/audio/audio_playback_service.dart';
import '../../core/audio/audio_recording_service.dart';
import '../../core/audio/self_echo_guard.dart';
import '../../core/security/key_vault.dart';
import '../../core/voice/cartesia_tts_provider.dart';
import '../../core/voice/deepgram_stt_provider.dart';
import '../../core/voice/elevenlabs_tts_provider.dart';
import '../../core/voice/openai_tts_provider.dart';
import '../../core/voice/streaming_tts_provider.dart';
import '../../core/voice/voice_pipeline.dart';
import '../../core/voice/voice_providers.dart';
import '../../core/voice/voice_session_controller.dart';
import '../../platform/android/android_bridge.dart';

/// Which voice path currently owns the session.
enum VoiceMode {
  /// No voice session.
  off,

  /// Cloud LiveTalk pipeline (Deepgram STT [+ Cartesia/ElevenLabs TTS]).
  cloud,

  /// Android on-device SpeechRecognizer hotword loop.
  device,
}

/// First-class voice session owner shared by `HomeScreen` and `VoiceScreen`.
///
/// Owns the whole voice lifecycle so any surface can drive it:
/// - session toggle (mic permission → cloud pipeline → device hotword → off)
/// - live transcript / spoken caption / mic level / turn state
/// - reply speech routing (pipeline TTS → standalone cloud TTS → device TTS)
/// - barge-in interrupts, mic mute, and self-echo guarding
///
/// The agent brain stays outside: finalized user utterances are delivered
/// through [onUtterance]; replies go back in through [speak].
class VoiceSessionManager extends ChangeNotifier {
  VoiceSessionManager({
    required KeyVault keyVault,
    required AudioRecordingService recorder,
    required AudioPlaybackService? Function() playbackResolver,
    required void Function(String text) onUtterance,
    void Function(String message)? onError,
    void Function(bool sessionActive)? onSessionActiveChanged,
  })  : _keyVault = keyVault,
        _recorder = recorder,
        _playbackResolver = playbackResolver,
        _onUtterance = onUtterance,
        _onError = onError,
        _onSessionActiveChanged = onSessionActiveChanged;

  final KeyVault _keyVault;
  final AudioRecordingService _recorder;
  final AudioPlaybackService? Function() _playbackResolver;
  final void Function(String text) _onUtterance;
  final void Function(String message)? _onError;
  final void Function(bool sessionActive)? _onSessionActiveChanged;

  final SelfEchoGuard _echoGuard = SelfEchoGuard();

  AndroidBridge? _bridge;
  VoicePipeline? _pipeline;
  StreamingTtsProvider? _cloudTts;
  StreamSubscription<String>? _utteranceSub;
  StreamSubscription<VoiceSessionEvent>? _sessionSub;

  StreamSubscription<Map<String, String?>>? _hotwordSub;
  StreamSubscription<String>? _partialSub;
  StreamSubscription<bool>? _ttsSub;
  StreamSubscription<bool>? _micPermSub;

  /// Auto-ends the session after this long with no user speech AND no
  /// assistant audio (agent "thinking" time doesn't count — a long tool
  /// turn must not kill the session mid-work).
  static const inactivityTimeout = Duration(minutes: 1);

  VoiceMode _mode = VoiceMode.off;
  bool _toggling = false;
  bool _pendingPermissionStart = false;
  bool _deviceListening = false;
  bool _deviceTtsSpeaking = false;
  bool _userSpeaking = false;
  bool _standaloneTtsSpeaking = false;
  double _micLevel = 0;
  String _liveTranscript = '';
  String _spokenText = '';
  String? _lastError;
  String _providerSummary = '';
  DateTime? _lastPlaybackAt;
  DateTime _lastActivityAt = DateTime.now();
  DateTime _lastLevelNotify = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _inactivityTimer;
  bool _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Marks user/assistant audio activity — resets the inactivity timer.
  void _noteActivity() => _lastActivityAt = DateTime.now();

  void _startInactivityTimer() {
    _inactivityTimer ??= Timer.periodic(
      const Duration(seconds: 5),
      (_) => _checkInactivity(),
    );
  }

  void _checkInactivity() {
    if (!isActive || _toggling) return;
    // An in-flight agent turn is activity — don't kill the session while
    // the brain is working even if it's silent for a while.
    if (sessionState == VoiceSessionState.thinking) {
      _lastActivityAt = DateTime.now();
      return;
    }
    if (DateTime.now().difference(_lastActivityAt) >= inactivityTimeout) {
      unawaited(_expireInactivity());
    }
  }

  bool _expiring = false;

  Future<void> _expireInactivity() async {
    if (_expiring) return;
    _expiring = true;
    try {
      await _stop();
      _fail('Voice session ended — 1 minute of inactivity.');
    } finally {
      _expiring = false;
    }
  }

  // ------------------------------------------------------------------
  // Public state
  // ------------------------------------------------------------------

  VoiceMode get mode => _mode;
  bool get isActive =>
      _mode == VoiceMode.cloud
          ? _pipeline?.isRunning == true
          : _deviceListening;
  bool get isCloud => _mode == VoiceMode.cloud && isActive;
  bool get toggling => _toggling;
  bool get userSpeaking => _userSpeaking;
  bool get muted => _pipeline?.muted ?? false;
  double get micLevel => _micLevel;
  String get liveTranscript => _liveTranscript;
  String get spokenText => _spokenText;
  String get providerSummary => _providerSummary;
  String? get lastError => _lastError;

  VoiceSessionState get sessionState =>
      _pipeline?.controller.state ?? VoiceSessionState.idle;

  /// True while assistant audio is (or was very recently) audible —
  /// used for echo guarding and VAD ducking decisions.
  bool get assistantAudioAudible =>
      _lastPlaybackAt != null &&
      DateTime.now().difference(_lastPlaybackAt!) <
          const Duration(milliseconds: 900);

  /// True while any voice path is producing assistant speech.
  bool get isAssistantSpeaking =>
      _deviceTtsSpeaking ||
      _standaloneTtsSpeaking ||
      sessionState == VoiceSessionState.speaking ||
      assistantAudioAudible;

  bool get isThinking => sessionState == VoiceSessionState.thinking;

  // ------------------------------------------------------------------
  // Platform bridge binding (Android voice services)
  // ------------------------------------------------------------------

  /// Attaches the Android bridge's voice streams. Idempotent — re-binding a
  /// new bridge instance (e.g. after `_initClients` reruns) detaches the old
  /// subscriptions first. Safe to call with the same instance repeatedly.
  void bindAndroidBridge(AndroidBridge bridge) {
    if (identical(_bridge, bridge)) return;
    _detachBridge();
    _bridge = bridge;

    _hotwordSub = bridge.hotwordStream.listen(_onHotword);
    _partialSub = bridge.partialTranscriptStream.listen(_onPartialTranscript);
    _ttsSub = bridge.isSpeakingStream.listen((speaking) {
      _deviceTtsSpeaking = speaking;
      if (speaking) _noteActivity();
      _notify();
    });
    _micPermSub = bridge.microphonePermissionStream.listen(_onMicPermission);
  }

  void _detachBridge() {
    _hotwordSub?.cancel();
    _hotwordSub = null;
    _partialSub?.cancel();
    _partialSub = null;
    _ttsSub?.cancel();
    _ttsSub = null;
    _micPermSub?.cancel();
    _micPermSub = null;
  }

  void _onMicPermission(bool granted) {
    if (!granted) return;
    if (_pendingPermissionStart) {
      _pendingPermissionStart = false;
      unawaited(toggle());
    } else if (_mode == VoiceMode.device && _deviceListening) {
      // Permission was revoked mid-session and restored — resume the loop.
      unawaited(_bridge?.startHotwordListening(hotwords: ['*']));
    }
  }

  void _onPartialTranscript(String partial) {
    if (_mode != VoiceMode.device || !_deviceListening) return;
    _liveTranscript = partial;
    _noteActivity();
    _notify();
  }

  /// Port of the old HomeScreen hotword handler: a recognized command is
  /// dispatched as a user utterance; an empty command keeps the loop alive.
  void _onHotword(Map<String, String?> data) {
    _noteActivity();
    final hotword = data['hotword'] ?? 'hey assistant';
    final command = data['command'] ?? '';
    final heard = hotword == 'stt' ? command : '$hotword $command'.trim();
    if (_echoGuard.isLikelyEcho(heard) || assistantAudioAudible) return;

    if (command.isNotEmpty) {
      unawaited(_bridge?.stopHotwordListening());
      _deviceListening = false;
      _liveTranscript = '';
      _notify();
      _deliverUtterance(command);
      return;
    }

    if (_mode == VoiceMode.device && _deviceListening) {
      unawaited(_bridge?.startHotwordListening(hotwords: ['*']));
    }
  }

  // ------------------------------------------------------------------
  // Session lifecycle
  // ------------------------------------------------------------------

  /// Toggles the voice session on/off. Safe to call from any surface —
  /// concurrent calls are coalesced.
  Future<void> toggle() async {
    if (_toggling) return;
    _toggling = true;
    _notify();
    try {
      if (isActive || _pipeline?.isRunning == true) {
        await _stop();
      } else {
        await _start();
      }
    } finally {
      _toggling = false;
      _notify();
    }
  }
  /// Ends the session unconditionally (tray "exit", leaving VoiceScreen).
  Future<void> stop() => _stop();

  Future<void> _start() async {
    _lastError = null;

    // A dead pipeline can linger after a transport failure — don't leak it.
    final stale = _pipeline;
    if (stale != null) {
      _pipeline = null;
      unawaited(stale.dispose());
    }

    // Mic permission gate (Android). The permission stream resumes the
    // start automatically once granted.
    final bridge = _bridge;
    if (bridge != null) {
      final hasMic = await bridge.isMicrophonePermissionGranted();
      if (!hasMic) {
        _pendingPermissionStart = true;
        _notify();
        await bridge.requestMicrophonePermission();
        return;
      }
    }

    if (await _startCloudPipeline()) {
      _activate(VoiceMode.cloud);
      return;
    }

    if (bridge != null) {
      final ok = await bridge.startHotwordListening(hotwords: ['*']);
      if (ok) {
        _deviceListening = true;
        _activate(VoiceMode.device);
        return;
      }
    }

    _fail(
      'BYOK voice unavailable — add your STT/TTS API key in '
      'Settings → Cloud Voice (LiveTalk) or grant mic permission.',
    );
  }

  void _activate(VoiceMode mode) {
    _mode = mode;
    if (mode == VoiceMode.device) _providerSummary = 'Device';
    _echoGuard.reset();
    _liveTranscript = '';
    _spokenText = '';
    _userSpeaking = false;
    _micLevel = 0;
    _noteActivity();
    _startInactivityTimer();
    _onSessionActiveChanged?.call(true);
    _notify();
  }

  Future<void> _stop() async {
    final pipeline = _pipeline;
    _pipeline = null;
    await _utteranceSub?.cancel();
    _utteranceSub = null;
    await _sessionSub?.cancel();
    _sessionSub = null;
    if (pipeline != null) {
      await pipeline.stop();
      unawaited(pipeline.dispose());
    }

    _deviceListening = false;
    unawaited(_bridge?.stopHotwordListening());

    final wasActive = _mode != VoiceMode.off || isActive;
    _mode = VoiceMode.off;
    _userSpeaking = false;
    _micLevel = 0;
    _liveTranscript = '';
    _spokenText = '';
    _providerSummary = '';
    _pendingPermissionStart = false;
    _inactivityTimer?.cancel();
    _inactivityTimer = null;
    if (wasActive) _onSessionActiveChanged?.call(false);
    _notify();
  }

  void _fail(String message) {
    _lastError = message;
    _onError?.call(message);
    _notify();
  }

  // ------------------------------------------------------------------
  // Cloud pipeline
  // ------------------------------------------------------------------

  /// Starts the LiveTalk pipeline when Deepgram STT is configured.
  /// Returns false so the caller can fall back to device hotword mode.
  Future<bool> _startCloudPipeline() async {
    final playback = _playbackResolver();
    if (playback == null) return false;

    final sttId = await _keyVault.getVoiceSttProvider();
    if (sttId == 'device') return false;
    final spec = VoiceProviders.byId(sttId);
    if (spec == null || spec.role != 'stt' || spec.id != 'deepgram') {
      return false;
    }
    final cfg = await VoiceProviders.resolve(_keyVault, spec);
    if (cfg == null) return false;

    StreamingTtsProvider? tts;
    String ttsLabel = 'device TTS';
    final ttsId = await _keyVault.getVoiceTtsProvider();
    if (ttsId != 'device') {
      final tspec = VoiceProviders.byId(ttsId);
      if (tspec != null && tspec.role == 'tts') {
        final tcfg = await VoiceProviders.resolve(_keyVault, tspec);
        if (tcfg != null) {
          tts = switch (tspec.id) {
            'cartesia' => CartesiaTtsProvider(
                apiKey: tcfg.apiKey,
                voiceId: tcfg.voice,
                modelId: tcfg.model,
                baseUrl: tcfg.baseUrl,
              ),
            'elevenlabs' => ElevenLabsTtsProvider(
                apiKey: tcfg.apiKey,
                voiceId: tcfg.voice,
                modelId: tcfg.model,
                baseUrl: tcfg.baseUrl,
              ),
            'openai' => OpenAiTtsProvider(
                apiKey: tcfg.apiKey,
                voiceId: tcfg.voice,
                modelId: tcfg.model,
                baseUrl: tcfg.baseUrl,
              ),
            _ => null,
          };
          if (tts != null) ttsLabel = tspec.displayName;
        }
      }
    }

    final pipeline = VoicePipeline(
      stt: DeepgramSttProvider(
        apiKey: cfg.apiKey,
        model: cfg.model,
        baseUrl: cfg.baseUrl,
      ),
      tts: tts,
      recorder: _recorder,
      playback: playback,
    );
    _pipeline = pipeline;
    _providerSummary = '${spec.displayName} · $ttsLabel';

    pipeline.onPlaybackChunk = () {
      _lastPlaybackAt = DateTime.now();
      _noteActivity();
    };
    pipeline.onUserSpeech = (speaking) {
      _userSpeaking = speaking;
      if (speaking) _noteActivity();
      _notify();
    };
    pipeline.onMicLevel = (rms) {
      // Throttle level notifications — the recorder emits ~20 chunks/sec.
      final now = DateTime.now();
      if (now.difference(_lastLevelNotify) <
          const Duration(milliseconds: 80)) {
        return;
      }
      _lastLevelNotify = now;
      _micLevel = (rms / 32768).clamp(0.0, 1.0);
      _notify();
    };
    pipeline.onSpeakChunk = (text) {
      _spokenText = text;
      _noteActivity();
      _notify();
    };

    _utteranceSub = pipeline.utterances.listen(_deliverUtterance);
    _sessionSub = pipeline.controller.events.listen((event) {
      if (event.error != null && event.error!.isNotEmpty) {
        _lastError = event.error;
        _onError?.call('Voice error: ${event.error}');
      } else if (event.partial != null && event.partial!.isNotEmpty) {
        _liveTranscript = event.partial!;
        _noteActivity();
        _notify();
      } else if (event.state != VoiceSessionState.speaking &&
          _spokenText.isNotEmpty) {
        // Left the speaking state — clear the live spoken caption.
        _spokenText = '';
        _notify();
      }
    });

    final ok = await pipeline.start();
    if (!ok) {
      await _utteranceSub?.cancel();
      _utteranceSub = null;
      await _sessionSub?.cancel();
      _sessionSub = null;
      await pipeline.dispose();
      _pipeline = null;
      _providerSummary = '';
      return false;
    }
    return true;
  }

  void _deliverUtterance(String text) {
    final pipeline = _pipeline;
    pipeline?.markThinking();
    _noteActivity();
    _liveTranscript = '';
    _spokenText = '';
    _notify();
    _onUtterance(text);
  }

  // ------------------------------------------------------------------
  // Speech output
  // ------------------------------------------------------------------

  /// Marks the current turn as thinking (agent working).
  void markThinking() => _pipeline?.markThinking();

  /// Returns the session to `listening` when it's parked in `thinking` —
  /// call at the end of an agent turn so failed/empty replies (which never
  /// reach [speak]) can't leave the turn state stuck.
  void markListening() {
    final c = _pipeline?.controller;
    if (c != null && c.state == VoiceSessionState.thinking) {
      c.resumeListening();
    }
  }

  /// Barge-in / manual interrupt of assistant speech.
  Future<void> interruptSpeaking() =>
      _pipeline?.interruptSpeaking() ?? Future.value();

  /// Clears the live user transcript caption (caption dismiss tap).
  void clearLiveTranscript() {
    if (_liveTranscript.isEmpty) return;
    _liveTranscript = '';
    _notify();
  }

  /// Mutes/unmutes mic capture for the cloud pipeline (device hotword mode
  /// has no software mute — the button is hidden there).
  void setMicMuted(bool muted) {
    final pipeline = _pipeline;
    if (pipeline == null) return;
    pipeline.muted = muted;
    if (muted) {
      _userSpeaking = false;
      _micLevel = 0;
    }
    _notify();
  }

  /// Drops the cached standalone cloud TTS provider — call after voice
  /// provider settings change so new keys/voices take effect.
  void invalidateTtsCache() {
    unawaited(_cloudTts?.close());
    _cloudTts = null;
  }

  /// Strips markdown syntax so TTS doesn't read "**", "```", "#" aloud.
  static String _speechSafe(String text) {
    var t = text.replaceAll('\r', '');
    t = t.replaceAll(RegExp(r'```[^\n]*\n?'), ' ');
    t = t.replaceAll(RegExp(r'^#{1,6}\s*', multiLine: true), '');
    t = t.replaceAll(RegExp(r'^>\s?', multiLine: true), '');
    t = t.replaceAll(RegExp(r'^\s*[-*•]\s+', multiLine: true), '');
    t = t.replaceAll(RegExp(r'^\s*\d+[.)]\s+', multiLine: true), '');
    t = t.replaceAll('**', '').replaceAll('`', '');
    t = t.replaceAll(RegExp(r'\*([^*\n]+)\*'), r'$1');
    return t.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  }

  /// Speaks [text] through the best available voice path: the active cloud
  /// pipeline, a standalone cloud TTS provider, or device TTS.
  Future<void> speak(String rawText) async {
    final text = _speechSafe(rawText);
    if (text.isEmpty || text.startsWith('Error:')) return;
    _noteActivity();
    _echoGuard.noteSpoken(text);

    final pipeline = _pipeline;
    if (pipeline != null && pipeline.isRunning && pipeline.tts != null) {
      unawaited(pipeline.speak(text));
      return;
    }

    // A capture pipeline may still be running (cloud STT + device/standalone
    // TTS). Duck the mic for the whole utterance so the VAD doesn't stream
    // the assistant's own voice back into STT — same protection
    // VoicePipeline.speak gets from notifyPlaybackStarted/Ended.
    final ducking = pipeline != null && pipeline.isRunning;
    if (ducking) _recorder.notifyPlaybackStarted();
    try {
      final tts = await _resolveCloudTts();
      if (tts != null) {
        await _speakWithTtsProvider(tts, text);
        return;
      }
      final bridge = _bridge;
      if (Platform.isAndroid && bridge != null) {
        await bridge.speakText(text);
        // speakText resolves on enqueue, not completion — keep the mic
        // ducked until native TTS actually reports idle.
        await _awaitDeviceSpeechEnd(text);
      }
    } finally {
      if (ducking) _recorder.notifyPlaybackEnded();
    }
  }

  /// Waits for device TTS to finish an utterance enqueued via
  /// `speakText`, bounded by a length-based estimate so a missed native
  /// event can never leave the mic ducked forever.
  Future<void> _awaitDeviceSpeechEnd(String text) async {
    final estimate = Duration(
      milliseconds: (text.length * 70).clamp(1500, 60000),
    );
    final deadline = DateTime.now().add(
      estimate + const Duration(seconds: 4),
    );

    var sawSpeaking = _deviceTtsSpeaking;
    final startDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (!sawSpeaking && DateTime.now().isBefore(startDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      sawSpeaking = _deviceTtsSpeaking;
    }
    if (!sawSpeaking) {
      // TTS never reported a start — likely failed; brief grace then done.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      return;
    }
    while (_deviceTtsSpeaking && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// Builds the configured standalone cloud TTS provider (Cartesia /
  /// ElevenLabs), cached for the app session. Null for 'device' or when
  /// no API key is configured.
  Future<StreamingTtsProvider?> _resolveCloudTts() async {
    final existing = _cloudTts;
    if (existing != null) return existing;
    final id = await _keyVault.getVoiceTtsProvider();
    if (id == 'device') return null;
    final spec = VoiceProviders.byId(id);
    if (spec == null || spec.role != 'tts') return null;
    final cfg = await VoiceProviders.resolve(_keyVault, spec);
    if (cfg == null) return null;
    final provider = switch (spec.id) {
      'cartesia' => CartesiaTtsProvider(
          apiKey: cfg.apiKey,
          voiceId: cfg.voice,
          modelId: cfg.model,
          baseUrl: cfg.baseUrl,
        ),
      'elevenlabs' => ElevenLabsTtsProvider(
          apiKey: cfg.apiKey,
          voiceId: cfg.voice,
          modelId: cfg.model,
          baseUrl: cfg.baseUrl,
        ),
      'openai' => OpenAiTtsProvider(
          apiKey: cfg.apiKey,
          voiceId: cfg.voice,
          modelId: cfg.model,
          baseUrl: cfg.baseUrl,
        ),
      _ => null,
    };
    _cloudTts = provider;
    return provider;
  }

  /// Streams a reply through a standalone cloud TTS provider (used when the
  /// voice pipeline isn't running — typed input or device-STT mode).
  Future<void> _speakWithTtsProvider(
    StreamingTtsProvider tts,
    String text,
  ) async {
    final playback = _playbackResolver();
    if (playback == null) return;
    _standaloneTtsSpeaking = true;
    _notify();
    try {
      for (final chunk in splitSpeechChunks(text)) {
        await for (final pcm in tts.synthesize(chunk)) {
          _lastPlaybackAt = DateTime.now();
          await playback.playChunk(pcm);
        }
      }
    } catch (_) {
      // TTS failures are non-fatal — the reply still lands in chat.
    } finally {
      _standaloneTtsSpeaking = false;
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _inactivityTimer?.cancel();
    unawaited(_stop());
    _detachBridge();
    unawaited(_cloudTts?.close());
    super.dispose();
  }
}
