import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../agent/agent_thought_bus.dart';

/// Event representing a tool call request from Gemini Live.
class GeminiToolCallEvent {
  final String callId;
  final String name;
  final Map<String, dynamic> arguments;
  final bool isNonBlocking;

  const GeminiToolCallEvent({
    required this.callId,
    required this.name,
    required this.arguments,
    this.isNonBlocking = false,
  });
}

/// Incremental chunk yielded by [GeminiLiveClient.streamGenerateContent].
class GeminiStreamChunk {
  final String? textDelta;
  final String? thoughtDelta;
  final Map<String, dynamic>? functionCall;

  const GeminiStreamChunk({
    this.textDelta,
    this.thoughtDelta,
    this.functionCall,
  });
}

/// Client for Google's Gemini Multimodal Live API (`gemini-3.8-live`) and
/// SSE streaming inference (`gemini-4-hydrogen` & `gemini-3.8-flash`).
class GeminiLiveClient {
  static const String liveHost = 'generativelanguage.googleapis.com';
  static const String defaultModel = 'models/gemini-3.8-live';
  static const String defaultExtendedThinkingLiveModel =
      'models/gemini-3.8-live-extended-thinking';
  static const String defaultHydrogenModel = 'gemini-4-hydrogen';
  static const String defaultFlashModel = 'gemini-3.8-flash';

  /// Forbidden setup keys that must NEVER be sent to `gemini-3.8-live`.
  static const Set<String> forbiddenLiveSetupKeys = <String>{
    'proactive_audio',
    'proactiveAudio',
    'enable_affective_dialog',
    'enableAffectiveDialog',
  };

  /// Sanitizes a Gemini Live `BidiGenerateContent` setup map by stripping
  /// forbidden `proactive_audio` / `enable_affective_dialog` keys and enforcing
  /// `responseModalities: ["AUDIO"]` with `outputAudioTranscription` enabled.
  static Map<String, dynamic> sanitizeLiveSetupPayload(
    Map<String, dynamic> rawPayload, {
    bool snakeCaseKeys = false,
  }) {
    Map<String, dynamic> scrubMap(Map<String, dynamic> src) {
      final out = <String, dynamic>{};
      src.forEach((k, v) {
        if (forbiddenLiveSetupKeys.contains(k)) return;
        if (v is Map<String, dynamic>) {
          out[k] = scrubMap(v);
        } else if (v is Map) {
          out[k] = scrubMap(Map<String, dynamic>.from(v));
        } else {
          out[k] = v;
        }
      });
      return out;
    }

    final cleaned = scrubMap(rawPayload);
    final setup = Map<String, dynamic>.from(
      (cleaned['setup'] as Map?) ?? <String, dynamic>{},
    );
    final genKey = snakeCaseKeys ? 'generation_config' : 'generationConfig';
    final outTxKey = snakeCaseKeys
        ? 'output_audio_transcription'
        : 'outputAudioTranscription';
    final genCfg = Map<String, dynamic>.from(
      (setup[genKey] as Map?) ?? <String, dynamic>{},
    );
    genCfg['responseModalities'] = const <String>['AUDIO'];
    setup[genKey] = genCfg;
    setup.putIfAbsent(outTxKey, () => <String, dynamic>{});
    cleaned['setup'] = setup;
    return cleaned;
  }

  /// Normalizes `thinkingLevel` per Gemini 4 / 3.8 model rules:
  /// - `gemini-3.8-flash`: `low | medium | high` ONLY (never `minimal`/`xhigh`).
  /// - `gemini-4-hydrogen`: `low | medium | high | xhigh` (never `minimal`).
  static String normalizeThinkingLevelForModel(String modelId, String level) {
    final cleanModel = modelId.toLowerCase();
    final lv = level.trim().toLowerCase();
    if (cleanModel.contains('flash')) {
      if (lv == 'minimal' || lv.isEmpty) return 'low';
      if (lv == 'xhigh') return 'high';
      if (lv == 'low' || lv == 'medium' || lv == 'high') return lv;
      return 'medium';
    }
    if (lv == 'minimal' || lv.isEmpty) return 'low';
    if (lv == 'low' || lv == 'medium' || lv == 'high' || lv == 'xhigh') {
      return lv;
    }
    return 'high';
  }

  /// Multi-step Reasoning, Computer Use, Sub-Agent, and Workflow tools that
  /// execute with `behavior: "NON_BLOCKING"` in Gemini Live so conversation and
  /// CoT narration continue without freezing the audio session.
  static const Set<String> nonBlockingToolNames = <String>{
    'plan_task',
    'execute_plan',
    'spawn_agent',
    'operate_app',
    'run_workflow',
    'generate_skill',
    'learn_skill',
    'cua_list_windows',
    'cua_get_window_state',
    'cua_act',
    'inspect_screen',
    'capture_screen',
    'reason_and_act',
    'delegate_to_pc',
    'unlock_device',
  };

  /// Returns true if [toolName] should execute asynchronously (`NON_BLOCKING`)
  /// in Gemini Live and return via `scheduling: "WHEN_IDLE"`.
  static bool isNonBlockingTool(String toolName) =>
      nonBlockingToolNames.contains(toolName);

  /// Upgrades any retired/deprecated Gemini 1.x/2.x model IDs (such as
  /// `gemini-2.5-flash`) to supported Gemini 4 / 3.8 identifiers.
  static String sanitizeModelId(
    String? raw, {
    String fallback = defaultHydrogenModel,
  }) {
    if (raw == null || raw.trim().isEmpty) {
      return fallback;
    }
    final clean = raw.trim();
    final bare = clean.startsWith('models/') ? clean.substring(7) : clean;
    final lower = bare.toLowerCase();
    if (lower.startsWith('gemini-1.') ||
        lower.startsWith('gemini-2.') ||
        lower.contains('2.5-flash') ||
        lower.contains('2.5-pro') ||
        lower.contains('2.0-flash')) {
      if (lower.contains('live') || lower.contains('native-audio')) {
        return 'gemini-3.8-live';
      }
      return fallback;
    }
    return bare;
  }

  final String? apiKey;
  final String host;
  final String model;
  final List<Map<String, dynamic>> toolDeclarations;
  final String systemInstruction;
  final bool enableLiveThinking;
  final int? liveThinkingBudget;
  final Map<String, dynamic>? extraSetupConfig;
  final AgentThoughtBus? thoughtBus;
  final WebSocketChannel Function(Uri uri)? channelFactory;

  /// When true, connects through the Firebase AI Logic proxy
  /// (`firebasevertexai.googleapis.com`) using the Firebase API key and a
  /// project-scoped model string instead of a Gemini Developer API key.
  /// Requires [firebaseApiKey] and [firebaseProjectId].
  ///
  /// When [firebaseLocation] is non-empty the client uses the Vertex AI
  /// (Agent Platform) backend: the `LlmBidiService` WebSocket path,
  /// `publishers/google` model strings, and location-scoped REST URLs.
  /// Leave it null/empty for the default Google AI backend.
  final bool useFirebaseEndpoint;
  final String? firebaseApiKey;
  final String? firebaseProjectId;
  final String? firebaseLocation;

  /// True when the Firebase AI Logic **Vertex AI** backend is selected.
  bool get isVertexFirebaseEndpoint =>
      useFirebaseEndpoint && (firebaseLocation?.isNotEmpty ?? false);

  // Wire-format key helpers: the Firebase AI Logic proxy speaks the same
  // BidiGenerateContent protocol but expects snake_case field names for
  // client messages and the setup block (matching the `firebase_ai` SDK).
  String get _realtimeInputKey =>
      useFirebaseEndpoint ? 'realtime_input' : 'realtimeInput';
  String get _clientContentKey =>
      useFirebaseEndpoint ? 'client_content' : 'clientContent';
  String get _turnCompleteKey =>
      useFirebaseEndpoint ? 'turn_complete' : 'turnComplete';
  String get _mediaChunksKey =>
      useFirebaseEndpoint ? 'media_chunks' : 'mediaChunks';
  String get _systemInstructionKey =>
      useFirebaseEndpoint ? 'system_instruction' : 'systemInstruction';
  String get _generationConfigKey =>
      useFirebaseEndpoint ? 'generation_config' : 'generationConfig';

  WebSocketChannel? _channel;
  final http.Client? _httpClient;
  StreamSubscription? _subscription;
  Completer<void>? _setupCompleter;
  ThoughtSession? _liveThoughtSession;

  final _audioOutputController = StreamController<Uint8List>.broadcast();
  final _toolCallController = StreamController<GeminiToolCallEvent>.broadcast();
  final _transcriptController = StreamController<String>.broadcast();
  final _thoughtController = StreamController<String>.broadcast();
  final _turnCompleteController = StreamController<void>.broadcast();
  final _connectionStateController = StreamController<bool>.broadcast();
  final _interruptionController = StreamController<void>.broadcast();

  final Set<String> _pendingBlockingCallIds = <String>{};
  bool _isConnected = false;
  bool _isModelTurnInProgress = false;

  GeminiLiveClient({
    this.apiKey,
    String? host,
    String model = defaultModel,
    this.toolDeclarations = const [],
    this.systemInstruction =
        'You are Zen, a calm, mindful, and intuitive on-device companion. '
            'You speak with warmth, clarity, and conciseness. You proactively '
            'help the user orchestrate their digital life across mobile and PC '
            'with high competence and effortless calm.',
    this.enableLiveThinking = false,
    this.liveThinkingBudget,
    this.extraSetupConfig,
    this.thoughtBus,
    this.channelFactory,
    this.useFirebaseEndpoint = false,
    this.firebaseApiKey,
    this.firebaseProjectId,
    this.firebaseLocation,
    http.Client? httpClient,
  })  : _httpClient = httpClient,
        host = host ?? liveHost,
        model = _resolveLiveModelId(
          model: model,
          enableLiveThinking: enableLiveThinking,
          liveThinkingBudget: liveThinkingBudget,
        );

  static String _resolveLiveModelId({
    required String model,
    required bool enableLiveThinking,
    required int? liveThinkingBudget,
  }) {
    final normalized = model.startsWith('models/') ? model : 'models/$model';
    final needsExtendedThinking =
        enableLiveThinking || liveThinkingBudget != null;
    if (needsExtendedThinking && normalized == defaultModel) {
      return defaultExtendedThinkingLiveModel;
    }
    return normalized;
  }

  /// Stream of raw 24kHz PCM16 audio chunks returned by Gemini Live.
  Stream<Uint8List> get audioOutputStream => _audioOutputController.stream;

  /// Stream of tool call requests initiated by Gemini Live.
  Stream<GeminiToolCallEvent> get toolCallStream => _toolCallController.stream;

  /// Stream of text transcripts or assistant utterances.
  Stream<String> get transcriptStream => _transcriptController.stream;

  /// Stream of Chain-of-Thought (`thought: true`) chunks from Gemini Live.
  Stream<String> get thoughtStream => _thoughtController.stream;

  /// Stream emitting whenever a Live `modelTurn` finishes (`turnComplete`).
  Stream<void> get turnCompleteStream => _turnCompleteController.stream;

  /// Stream emitting when user barge-in / interruption is detected.
  Stream<void> get interruptionStream => _interruptionController.stream;

  /// Stream indicating whether the live socket is active.
  Stream<bool> get connectionStateStream => _connectionStateController.stream;

  bool get isConnected => _isConnected;
  bool get isReady =>
      _isConnected && _setupCompleter != null && _setupCompleter!.isCompleted;

  /// True when Gemini Live has no blocking tool call awaiting response and is
  /// not mid-utterance, making it safe to inject background CoT narration.
  bool get isIdleForNarration =>
      isReady && _pendingBlockingCallIds.isEmpty && !_isModelTurnInProgress;

  /// Connects to the Gemini Live WebSocket endpoint and sends setup payload.
  Future<void> connect({Duration timeout = const Duration(seconds: 15)}) async {
    if (_isConnected) return;

    final firebaseKey = firebaseApiKey ?? '';
    final uri = !useFirebaseEndpoint
        ? Uri.parse(
            'wss://$host/ws/google.ai.generativelanguage.v1beta.'
            'GenerativeService.BidiGenerateContent?key=$apiKey',
          )
        : isVertexFirebaseEndpoint
            ? Uri.parse(
                'wss://firebasevertexai.googleapis.com/ws/'
                'google.firebase.vertexai.v1beta.LlmBidiService/'
                'BidiGenerateContent/locations/${firebaseLocation ?? ''}'
                '?key=$firebaseKey',
              )
            : Uri.parse(
                'wss://firebasevertexai.googleapis.com/ws/'
                'google.firebase.vertexai.v1beta.GenerativeService/'
                'BidiGenerateContent?key=$firebaseKey',
              );
    assert(
      !useFirebaseEndpoint ||
          ((firebaseApiKey?.isNotEmpty ?? false) &&
              (firebaseProjectId?.isNotEmpty ?? false)),
      'Firebase Live endpoint requires firebaseApiKey and firebaseProjectId.',
    );

    _setupCompleter = Completer<void>();
    _pendingBlockingCallIds.clear();
    _isModelTurnInProgress = false;
    _channel = channelFactory != null
        ? channelFactory!(uri)
        : WebSocketChannel.connect(uri);

    _subscription = _channel!.stream.listen(
      _handleServerMessage,
      onError: (error) {
        if (_setupCompleter != null && !_setupCompleter!.isCompleted) {
          _setupCompleter!.completeError(error);
        }
        _handleDisconnect();
      },
      onDone: () {
        if (_setupCompleter != null && !_setupCompleter!.isCompleted) {
          _setupCompleter!.completeError(
            StateError('WebSocket closed before setup completed.'),
          );
        }
        _handleDisconnect();
      },
    );

    _sendSetupMessage();

    try {
      await _setupCompleter!.future.timeout(timeout);
    } catch (e) {
      await disconnect();
      rethrow;
    }

    _isConnected = true;
    _connectionStateController.add(true);
  }

  void _sendSetupMessage() {
    final liveDeclarations = toolDeclarations.map((decl) {
      final name = decl['name']?.toString() ?? '';
      if (isNonBlockingTool(name) && !decl.containsKey('behavior')) {
        return <String, dynamic>{
          ...decl,
          'behavior': 'NON_BLOCKING',
        };
      }
      return decl;
    }).toList();

    final wantsThinking = enableLiveThinking ||
        liveThinkingBudget != null ||
        model.toLowerCase().contains('thinking');

    // Firebase AI Logic expects a project-scoped model string; the
    // Developer API uses `models/<name>`, the Google AI backend uses
    // `projects/<pid>/models/<name>`, and the Vertex backend uses
    // `projects/<pid>/locations/<loc>/publishers/google/models/<name>`.
    final bareModel = model.startsWith('models/') ? model.substring(7) : model;
    final setupModel = !useFirebaseEndpoint
        ? model
        : isVertexFirebaseEndpoint
            ? 'projects/${firebaseProjectId ?? ''}/locations/'
                '${firebaseLocation ?? ''}/publishers/google/models/'
                '$bareModel'
            : 'projects/${firebaseProjectId ?? ''}/models/$bareModel';

    final rawSetupPayload = <String, dynamic>{
      'setup': <String, dynamic>{
        if (extraSetupConfig != null) ...extraSetupConfig!,
        'model': setupModel,
        _generationConfigKey: <String, dynamic>{
          'responseModalities': const <String>['AUDIO'],
          'speechConfig': {
            'voiceConfig': {
              'prebuiltVoiceConfig': {
                'voiceName': 'Puck',
              }
            }
          },
          if (wantsThinking)
            'thinkingConfig': <String, dynamic>{
              'thinkingLevel': 'HIGH',
              if (liveThinkingBudget != null)
                'thinkingBudget': liveThinkingBudget,
              'includeThoughts': true,
            },
        },
        useFirebaseEndpoint
            ? 'output_audio_transcription'
            : 'outputAudioTranscription': <String, dynamic>{},
        if (liveDeclarations.isNotEmpty)
          'tools': [
            {'functionDeclarations': liveDeclarations}
          ],
        _systemInstructionKey: {
          'parts': [
            {'text': systemInstruction}
          ]
        }
      }
    };

    final setupPayload = sanitizeLiveSetupPayload(
      rawSetupPayload,
      snakeCaseKeys: useFirebaseEndpoint,
    );
    _channel?.sink.add(jsonEncode(setupPayload));
  }

  /// Sends a real-time chunk of 24kHz or 16kHz PCM audio bytes.
  void sendAudioChunk(Uint8List pcmBytes, {int sampleRate = 24000}) {
    if (!_isConnected ||
        _channel == null ||
        !(_setupCompleter?.isCompleted ?? false)) {
      return;
    }

    final payload = {
      _realtimeInputKey: {
        _mediaChunksKey: [
          {
            'mimeType': 'audio/pcm;rate=$sampleRate',
            'data': base64Encode(pcmBytes),
          }
        ]
      }
    };

    _channel?.sink.add(jsonEncode(payload));
  }

  /// Sends a text message / user prompt turn over the live session.
  void sendTextMessage(String text) {
    if (!_isConnected ||
        _channel == null ||
        !(_setupCompleter?.isCompleted ?? false)) {
      return;
    }

    final payload = {
      _clientContentKey: {
        'turns': [
          {
            'role': 'user',
            'parts': [
              {'text': text}
            ]
          }
        ],
        _turnCompleteKey: true
      }
    };

    _channel?.sink.add(jsonEncode(payload));
  }

  /// Feeds a concise Chain-of-Thought beat from `gemini-4-hydrogen`,
  /// `gemini-3.8-flash`, or a `SubAgent` into Gemini Live when the voice
  /// channel is idle so Zen naturally voices what its reasoning/CUA agents are
  /// thinking in real time.
  bool sendThoughtNarration({
    required String agentRole,
    required String spokenBeat,
  }) {
    if (!isIdleForNarration || _channel == null || spokenBeat.trim().isEmpty) {
      return false;
    }

    final prompt =
        '[Internal Agent Thought from $agentRole]: "${spokenBeat.trim()}"\n'
        'Speak a brief, calm 1-sentence natural thought update aloud so the '
        'user can follow your reasoning while background work continues.';

    final payload = {
      _clientContentKey: {
        'turns': [
          {
            'role': 'user',
            'parts': [
              {'text': prompt}
            ]
          }
        ],
        _turnCompleteKey: true
      }
    };

    _isModelTurnInProgress = true;
    _channel?.sink.add(jsonEncode(payload));
    return true;
  }

  /// Sends a JPEG screen capture or camera frame.
  void sendImageFrame(Uint8List jpegBytes) {
    if (!_isConnected ||
        _channel == null ||
        !(_setupCompleter?.isCompleted ?? false)) {
      return;
    }

    final payload = {
      _realtimeInputKey: {
        _mediaChunksKey: [
          {
            'mimeType': 'image/jpeg',
            'data': base64Encode(jpegBytes),
          }
        ]
      }
    };

    _channel?.sink.add(jsonEncode(payload));
  }

  /// Responds to a tool call request with execution results.
  ///
  /// For `NON_BLOCKING` function calls, pass [scheduling] (`"WHEN_IDLE"`,
  /// `"INTERRUPT"`, or `"SILENT"`).
  void sendToolResponse({
    required String callId,
    String? name,
    required Map<String, dynamic> result,
    String? scheduling,
  }) {
    _pendingBlockingCallIds.remove(callId);
    if (!_isConnected ||
        _channel == null ||
        !(_setupCompleter?.isCompleted ?? false)) {
      return;
    }

    final effectiveScheduling = scheduling ??
        (name != null && isNonBlockingTool(name) ? 'WHEN_IDLE' : null);

    final payload = {
      'toolResponse': {
        'functionResponses': [
          {
            'id': callId,
            if (name != null) 'name': name,
            'response': {
              'output': result,
              if (effectiveScheduling != null)
                'scheduling': effectiveScheduling,
            },
          }
        ]
      }
    };

    _channel?.sink.add(jsonEncode(payload));
  }

  void _handleServerMessage(dynamic rawMessage) {
    try {
      final data = jsonDecode(rawMessage as String) as Map<String, dynamic>;

      // 0. Handle setup completion
      if (data.containsKey('setupComplete')) {
        if (_setupCompleter != null && !_setupCompleter!.isCompleted) {
          _setupCompleter!.complete();
        }
        return;
      }

      // Handle server error message
      if (data.containsKey('error')) {
        final err = data['error'];
        final errMsg = (err is Map && err['message'] != null)
            ? err['message'].toString()
            : err.toString();
        if (_setupCompleter != null && !_setupCompleter!.isCompleted) {
          _setupCompleter!.completeError(StateError(errMsg));
        }
        if (!_transcriptController.isClosed) {
          _transcriptController.add('[Gemini Live Error: $errMsg]');
        }
        _handleDisconnect();
        return;
      }

      // Handle server goAway notice
      if (data.containsKey('goAway')) {
        _handleDisconnect();
        return;
      }

      // 1. Process Server Content (Audio / Text / Thought / Interruption)
      if (data.containsKey('serverContent')) {
        final content = data['serverContent'] as Map<String, dynamic>;

        if (content['interrupted'] == true) {
          _isModelTurnInProgress = false;
          _liveThoughtSession?.complete();
          _liveThoughtSession = null;
          if (!_interruptionController.isClosed) {
            _interruptionController.add(null);
          }
          if (!_transcriptController.isClosed) {
            _transcriptController.add('[Interrupted by user]');
          }
        }

        if (content.containsKey('modelTurn')) {
          _isModelTurnInProgress = true;
          final modelTurn = content['modelTurn'] as Map<String, dynamic>;
          final parts = modelTurn['parts'] as List<dynamic>?;

          if (parts != null) {
            for (final part in parts) {
              if (part is Map<String, dynamic>) {
                // Audio chunk
                if (part.containsKey('inlineData')) {
                  final inline = part['inlineData'] as Map<String, dynamic>;
                  final base64Audio = inline['data'] as String?;
                  if (base64Audio != null) {
                    final bytes = base64Decode(base64Audio);
                    if (!_audioOutputController.isClosed) {
                      _audioOutputController.add(bytes);
                    }
                  }
                }
                // Text or Thought part
                if (part.containsKey('text')) {
                  final text = part['text'] as String;
                  if (part['thought'] == true) {
                    if (!_thoughtController.isClosed) {
                      _thoughtController.add(text);
                    }
                    final bus = thoughtBus ?? AgentThoughtBus.instance;
                    final cleanModel = model.startsWith('models/')
                        ? model.substring(7)
                        : model;
                    _liveThoughtSession ??= bus.startSession(
                      agentId: 'gemini_live',
                      agentRole: 'Zen Live',
                      model: cleanModel,
                    );
                    _liveThoughtSession!.addDelta(text);
                    continue;
                  }
                  final lower = text.trim().toLowerCase();
                  if (lower.startsWith('thinking with') ||
                      lower.startsWith('thinking process')) {
                    if (!_thoughtController.isClosed) {
                      _thoughtController.add(text);
                    }
                    continue;
                  }
                  if (!_transcriptController.isClosed) {
                    _transcriptController.add(text);
                  }
                }
              }
            }
          }
        }

        if (content.containsKey('outputTranscription')) {
          final outTx = content['outputTranscription'];
          final txText = outTx is Map ? outTx['text']?.toString() : null;
          if (txText != null &&
              txText.isNotEmpty &&
              !_transcriptController.isClosed) {
            _transcriptController.add(txText);
          }
        }

        if (content['turnComplete'] == true) {
          _isModelTurnInProgress = false;
          _liveThoughtSession?.complete();
          _liveThoughtSession = null;
          if (!_turnCompleteController.isClosed) {
            _turnCompleteController.add(null);
          }
        }
      }

      // 2. Process Tool Calls from Gemini Live
      if (data.containsKey('toolCall')) {
        final toolCall = data['toolCall'] as Map<String, dynamic>;
        final functionCalls = toolCall['functionCalls'] as List<dynamic>?;

        if (functionCalls != null) {
          for (final call in functionCalls) {
            if (call is Map<String, dynamic>) {
              final id = call['id'] as String? ??
                  'call_${DateTime.now().millisecondsSinceEpoch}';
              final name = call['name'] as String;
              final args = (call['args'] as Map<String, dynamic>?) ?? {};
              final nonBlocking = isNonBlockingTool(name);
              if (!nonBlocking) {
                _pendingBlockingCallIds.add(id);
              }

              if (!_toolCallController.isClosed) {
                _toolCallController.add(
                  GeminiToolCallEvent(
                    callId: id,
                    name: name,
                    arguments: args,
                    isNonBlocking: nonBlocking,
                  ),
                );
              }
            }
          }
        }
      }
    } catch (_) {
      // Discard malformed packet
    }
  }

  void _handleDisconnect() {
    _isConnected = false;
    _isModelTurnInProgress = false;
    _pendingBlockingCallIds.clear();
    _liveThoughtSession?.complete();
    _liveThoughtSession = null;
    if (_setupCompleter != null && !_setupCompleter!.isCompleted) {
      _setupCompleter!.completeError(
        StateError('Disconnected before setup completed.'),
      );
    }
    if (!_connectionStateController.isClosed) {
      _connectionStateController.add(false);
    }
  }

  Future<void> disconnect() async {
    _isConnected = false;
    _isModelTurnInProgress = false;
    _pendingBlockingCallIds.clear();
    _liveThoughtSession?.complete();
    _liveThoughtSession = null;
    await _subscription?.cancel();
    _subscription = null;
    await _channel?.sink.close();
    _channel = null;
    if (_setupCompleter != null && !_setupCompleter!.isCompleted) {
      _setupCompleter!.completeError(StateError('Client disconnected.'));
    }
    if (!_connectionStateController.isClosed) {
      _connectionStateController.add(false);
    }
  }

  /// True SSE streaming inference (`:streamGenerateContent?alt=sse`) for
  /// `gemini-4-hydrogen` and `gemini-3.8-flash`, yielding incremental
  /// `thoughtDelta` (`includeThoughts: true`), `textDelta`, and `functionCall`
  /// chunks in real time.
  Stream<GeminiStreamChunk> streamGenerateContent({
    required String prompt,
    String? systemInstruction,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.7,
    String? modelOverride,
    String? thinkingLevel,
    bool includeThoughts = true,
    String? responseMimeType,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    http.Client? httpClient,
  }) async* {
    final client = httpClient ?? _httpClient ?? http.Client();
    try {
      final rawModel =
          (modelOverride != null && modelOverride.trim().isNotEmpty)
              ? sanitizeModelId(modelOverride)
              : model;
      final cleanModel =
          rawModel.startsWith('models/') ? rawModel.substring(7) : rawModel;
      final isGemini4 = cleanModel.toLowerCase().startsWith('gemini-4');

      final uri = _restModelUri(
        cleanModel,
        'streamGenerateContent',
        sse: true,
      );

      final userParts = <Map<String, dynamic>>[
        if (imageBytes != null && imageBytes.isNotEmpty)
          {
            'inlineData': {
              'mimeType': imageMimeType,
              'data': base64Encode(imageBytes),
            },
          },
        {'text': prompt},
      ];

      final hasThinkingLevel =
          thinkingLevel != null && thinkingLevel.trim().isNotEmpty;
      final normalizedStreamThinking = hasThinkingLevel
          ? normalizeThinkingLevelForModel(cleanModel, thinkingLevel)
          : null;
      final generationConfig = <String, dynamic>{
        if (!isGemini4) 'temperature': temperature,
        if (isGemini4) 'maxOutputTokens': 65536,
        if (normalizedStreamThinking != null || includeThoughts)
          'thinkingConfig': <String, dynamic>{
            if (normalizedStreamThinking != null)
              'thinkingLevel': normalizedStreamThinking,
            if (includeThoughts) 'includeThoughts': true,
          },
        if (responseMimeType != null &&
            responseMimeType.isNotEmpty &&
            (toolDeclarations == null || toolDeclarations.isEmpty))
          'responseMimeType': responseMimeType,
      };

      final payload = <String, dynamic>{
        'contents': [
          {
            'role': 'user',
            'parts': userParts,
          }
        ],
        if (systemInstruction != null && systemInstruction.isNotEmpty)
          'systemInstruction': {
            'parts': [
              {'text': systemInstruction}
            ]
          },
        if (generationConfig.isNotEmpty) 'generationConfig': generationConfig,
        if (toolDeclarations != null && toolDeclarations.isNotEmpty)
          'tools': [
            {'functionDeclarations': toolDeclarations}
          ],
      };

      final request = http.Request('POST', uri)
        ..headers['Content-Type'] = 'application/json'
        ..headers['Accept'] = 'text/event-stream'
        ..body = jsonEncode(payload);

      final streamedResponse = await client.send(request);
      if (streamedResponse.statusCode < 200 ||
          streamedResponse.statusCode >= 300) {
        final errBody = await streamedResponse.stream.bytesToString();
        throw StateError(
          'Gemini stream ($cleanModel) failed '
          '(${streamedResponse.statusCode}): $errBody',
        );
      }

      final lines = streamedResponse.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter());

      await for (final line in lines) {
        final trimmed = line.trim();
        if (!trimmed.startsWith('data:')) continue;
        final jsonStr = trimmed.substring(5).trim();
        if (jsonStr.isEmpty || jsonStr == '[DONE]') continue;

        final Map<String, dynamic> frame;
        try {
          frame = jsonDecode(jsonStr) as Map<String, dynamic>;
        } catch (_) {
          continue;
        }

        final candidates = frame['candidates'] as List<dynamic>?;
        if (candidates == null || candidates.isEmpty) continue;
        final content = candidates.first['content'] as Map<String, dynamic>?;
        final parts = content?['parts'] as List<dynamic>?;
        if (parts == null) continue;

        for (final part in parts) {
          if (part is! Map<String, dynamic>) continue;
          if (part.containsKey('functionCall')) {
            final fn = part['functionCall'] as Map<String, dynamic>;
            yield GeminiStreamChunk(
              functionCall: <String, dynamic>{
                'action': 'tool_call',
                'tool': fn['name'],
                'args': fn['args'] ?? <String, dynamic>{},
              },
            );
          } else if (part.containsKey('text')) {
            final text = part['text'] as String;
            if (part['thought'] == true) {
              yield GeminiStreamChunk(thoughtDelta: text);
            } else {
              yield GeminiStreamChunk(textDelta: text);
            }
          }
        }
      }
    } finally {
      if (httpClient == null && _httpClient == null) {
        client.close();
      }
    }
  }

  /// Direct Gemini API inference call (`gemini-4-hydrogen` or
  /// `gemini-3.8-flash`).
  Future<String> generateContent({
    required String prompt,
    String? systemInstruction,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.7,
    String? modelOverride,
    String? thinkingLevel,
    String? responseMimeType,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    http.Client? httpClient,
  }) async {
    final client = httpClient ?? _httpClient ?? http.Client();
    try {
      final rawModel =
          (modelOverride != null && modelOverride.trim().isNotEmpty)
              ? sanitizeModelId(modelOverride)
              : model;
      final cleanModel =
          rawModel.startsWith('models/') ? rawModel.substring(7) : rawModel;
      final isGemini4 = cleanModel.toLowerCase().startsWith('gemini-4');

      final uri = _restModelUri(cleanModel, 'generateContent');
      final headers = <String, String>{
        'Content-Type': 'application/json',
      };

      final userParts = <Map<String, dynamic>>[
        if (imageBytes != null && imageBytes.isNotEmpty)
          {
            'inlineData': {
              'mimeType': imageMimeType,
              'data': base64Encode(imageBytes),
            },
          },
        {'text': prompt},
      ];

      final generationConfig = <String, dynamic>{
        // Gemini 4 Hydrogen deprecates temperature/topP/topK sampling params.
        if (!isGemini4) 'temperature': temperature,
        if (isGemini4) 'maxOutputTokens': 65536,
        if (thinkingLevel != null && thinkingLevel.trim().isNotEmpty)
          'thinkingConfig': {
            'thinkingLevel':
                normalizeThinkingLevelForModel(cleanModel, thinkingLevel),
          },
        if (responseMimeType != null &&
            responseMimeType.isNotEmpty &&
            (toolDeclarations == null || toolDeclarations.isEmpty))
          'responseMimeType': responseMimeType,
      };

      final payload = {
        'contents': [
          {
            'role': 'user',
            'parts': userParts,
          }
        ],
        if (systemInstruction != null && systemInstruction.isNotEmpty)
          'systemInstruction': {
            'parts': [
              {'text': systemInstruction}
            ]
          },
        if (generationConfig.isNotEmpty) 'generationConfig': generationConfig,
        if (toolDeclarations != null && toolDeclarations.isNotEmpty)
          'tools': [
            {'functionDeclarations': toolDeclarations}
          ]
      };

      final response = await client.post(
        uri,
        headers: headers,
        body: jsonEncode(payload),
      );

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final candidates = data['candidates'] as List<dynamic>?;
        if (candidates != null && candidates.isNotEmpty) {
          final content = candidates[0]['content'] as Map<String, dynamic>?;
          final parts = content?['parts'] as List<dynamic>?;
          if (parts != null && parts.isNotEmpty) {
            for (final part in parts) {
              if (part is Map<String, dynamic>) {
                if (part.containsKey('functionCall')) {
                  final fn = part['functionCall'] as Map<String, dynamic>;
                  return jsonEncode({
                    'action': 'tool_call',
                    'tool': fn['name'],
                    'args': fn['args'] ?? {},
                  });
                }
                if (part.containsKey('text')) {
                  if (part['thought'] == true) continue;
                  final text = (part['text'] as String).trim();
                  if (text.toLowerCase().startsWith('thinking with') ||
                      text.toLowerCase().startsWith('thinking process')) {
                    continue;
                  }
                  return text;
                }
              }
            }
          }
        }
        return '';
      } else {
        throw StateError(
          'Gemini inference ($cleanModel) failed '
          '(${response.statusCode}): ${response.body}',
        );
      }
    } finally {
      if (httpClient == null && _httpClient == null) {
        client.close();
      }
    }
  }

  /// Builds the REST endpoint for `generateContent`/`streamGenerateContent`.
  /// In Firebase mode this targets the Firebase AI Logic proxy
  /// (`firebasevertexai.googleapis.com`) with the Firebase API key and a
  /// project-scoped model path; otherwise the Gemini Developer API host.
  Uri _restModelUri(String cleanModel, String task, {bool sse = false}) {
    final sseParam = sse ? '&alt=sse' : '';
    if (!useFirebaseEndpoint) {
      return Uri.parse(
        'https://$host/v1beta/models/$cleanModel:$task'
        '?key=$apiKey$sseParam',
      );
    }
    if (isVertexFirebaseEndpoint) {
      return Uri.parse(
        'https://firebasevertexai.googleapis.com/v1beta/projects/'
        '${firebaseProjectId ?? ''}/locations/${firebaseLocation ?? ''}/'
        'publishers/google/models/$cleanModel:$task'
        '?key=${firebaseApiKey ?? ''}$sseParam',
      );
    }
    return Uri.parse(
      'https://firebasevertexai.googleapis.com/v1beta/projects/'
      '${firebaseProjectId ?? ''}/models/$cleanModel:$task'
      '?key=${firebaseApiKey ?? ''}$sseParam',
    );
  }

  /// Tests Gemini API connection (`gemini-4-hydrogen` / `gemini-3.8-flash`).
  Future<Map<String, dynamic>> testConnection({http.Client? httpClient}) async {
    final client = httpClient ?? _httpClient ?? http.Client();
    final stopwatch = Stopwatch()..start();
    try {
      final cleanModel =
          model.startsWith('models/') ? model.substring(7) : model;

      final uri = _restModelUri(cleanModel, 'generateContent');
      final headers = <String, String>{
        'Content-Type': 'application/json',
      };

      final isGemini4 = cleanModel.toLowerCase().startsWith('gemini-4');
      final payload = {
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': 'Ping test. Reply with: OK'}
            ]
          }
        ],
        'generationConfig': {
          'maxOutputTokens': isGemini4 ? 256 : 16,
          if (isGemini4) 'thinkingConfig': {'thinkingLevel': 'low'},
        }
      };

      final response = await client
          .post(
            uri,
            headers: headers,
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 10));

      stopwatch.stop();

      if (response.statusCode == 200) {
        return {
          'success': true,
          'latencyMs': stopwatch.elapsedMilliseconds,
          'model': model,
          'endpoint': host,
          'auth': 'API Key',
        };
      } else {
        return {
          'success': false,
          'statusCode': response.statusCode,
          'error': response.body,
          'latencyMs': stopwatch.elapsedMilliseconds,
          'auth': 'API Key',
        };
      }
    } catch (e) {
      stopwatch.stop();
      return {
        'success': false,
        'error': e.toString(),
        'latencyMs': stopwatch.elapsedMilliseconds,
      };
    } finally {
      if (httpClient == null && _httpClient == null) {
        client.close();
      }
    }
  }

  void dispose() {
    disconnect();
    if (!_audioOutputController.isClosed) {
      _audioOutputController.close();
    }
    if (!_toolCallController.isClosed) {
      _toolCallController.close();
    }
    if (!_transcriptController.isClosed) {
      _transcriptController.close();
    }
    if (!_thoughtController.isClosed) {
      _thoughtController.close();
    }
    if (!_turnCompleteController.isClosed) {
      _turnCompleteController.close();
    }
    if (!_connectionStateController.isClosed) {
      _connectionStateController.close();
    }
    if (!_interruptionController.isClosed) {
      _interruptionController.close();
    }
  }
}
