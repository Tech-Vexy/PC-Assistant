import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:firebase_core/firebase_core.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../../../core/agent/agent_thought_bus.dart';
import '../../../core/agent/dartantic_agent.dart';
import '../../../core/audio/audio_playback_service.dart';
import '../../../core/audio/audio_recording_service.dart';
import '../../../core/audio/self_echo_guard.dart';
import '../../../core/database/local_database.dart';
import '../../../core/device_context/device_context_engine.dart';
import '../../../core/intent/intent_compiler.dart';
import '../../../core/memory/memory_extractor.dart';
import '../../../core/memory/memory_recall.dart';
import '../../../core/memory/memory_vector.dart';
import '../../../core/network/byok_provider_catalog.dart';
import '../../../core/network/gemini_live_client.dart';
import '../../../core/network/dartantic_firebase_agent.dart';
import '../../../core/network/pc_bridge_client.dart';
import '../../../core/security/key_vault.dart';
import '../../../core/security/sensitive_app_guard.dart';
import '../../../platform/android/android_bridge.dart';
import '../../../platform/desktop/desktop_driver.dart';
import '../../tools/tool_definition.dart';
import '../../tools/tool_dispatcher.dart';
import '../../../core/video/camera_streaming_service.dart';
import '../../../core/workflow/workflow_scheduler_service.dart';
import '../theme/zen_theme.dart';
import '../widgets/adaptive_components.dart';
import '../widgets/animated_glass_orb.dart';
import '../widgets/glass_container.dart';
import 'chat_tab.dart';
import 'security_shield_tab.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  final KeyVault keyVault;
  final LocalDatabase database;
  final SensitiveAppGuard guard;

  const HomeScreen({
    super.key,
    required this.keyVault,
    required this.database,
    required this.guard,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final AudioRecordingService _audioRecorder = AudioRecordingService();
  final SelfEchoGuard _selfEchoGuard = SelfEchoGuard();
  DateTime? _lastAudioChunkAt;
  AudioPlaybackService? _audioPlayback;

  GeminiLiveClient? _liveClient;
  DartanticFirebaseAgent? _dartanticAgent;
  ToolDispatcher? _dispatcher;
  AndroidBridge? _androidBridge;
  DesktopDriver? _desktopDriver;
  PcBridgeClient? _pcBridgeClient;

  bool _isConnecting = false;
  bool _isConnected = false;
  bool _isLocalSttActive = false;
  bool _isThinking = false;
  bool _isWaitingForMicPermission = false;
  bool _isUserSpeaking = false;
  Timer? _playbackEndTimer;
  String? _activePackage;
  bool _isAccessibilityEnabled = false;
  bool _isBatteryOptimizationIgnored = true;
  bool _isUsageAccessGranted = true;
  final List<ChatMessage> _chatMessages = [];

  StreamSubscription? _transcriptSub;
  StreamSubscription? _toolCallSub;
  StreamSubscription? _connSub;
  StreamSubscription? _activePackageSub;
  StreamSubscription? _shieldAlertSub;
  StreamSubscription? _trayActionSub;
  StreamSubscription? _audioOutputSub;
  StreamSubscription? _interruptionSub;
  StreamSubscription? _hotwordSub;
  StreamSubscription? _micPermSub;

  List<Map<String, dynamic>> _pendingPcApprovals = [];
  Timer? _approvalPollTimer;
  StreamSubscription? _pcEventsSub;
  StreamSubscription? _pcRelaySub;
  StreamSubscription? _notifPostedSub;

  late final CameraStreamingService _cameraStreaming;
  DeviceContextEngine? _deviceContextEngine;
  IntentCompiler? _intentCompiler;
  WorkflowSchedulerService? _workflowScheduler;
  bool _isCameraStreaming = false;
  StreamSubscription? _cameraStreamSub;

  String _currentVoiceTranscript = '';
  bool _isTtsSpeaking = false;
  final TextEditingController _textController = TextEditingController();

  StreamSubscription? _partialTranscriptSub;
  StreamSubscription? _ttsSub;
  StreamSubscription? _thoughtStreamSub;
  StreamSubscription? _spokenBeatSub;
  StreamSubscription? _liveThoughtSub;
  Timer? _thoughtClearTimer;

  bool _voiceThoughtsEnabled = true;
  String _activeThoughtRole = '';
  String _activeThoughtModel = '';
  String _activeThoughtPreview = '';

  late final MemoryRecallEngine _memoryRecall;
  int? _currentSessionId;

  @override
  void initState() {
    super.initState();
    _memoryRecall = MemoryRecallEngine(widget.database);
    _ensureSession();
    WidgetsBinding.instance.addObserver(this);
    _cameraStreaming = CameraStreamingService(guard: widget.guard);
    _cameraStreamSub = _cameraStreaming.streamingStateStream.listen((active) {
      if (mounted) setState(() => _isCameraStreaming = active);
    });
    _thoughtStreamSub =
        AgentThoughtBus.instance.stream.listen(_onAgentThoughtEvent);
    _spokenBeatSub =
        AgentThoughtBus.instance.spokenBeatStream.listen(_onSpokenThoughtBeat);

    _initClients();
  }

  void _onAgentThoughtEvent(AgentThoughtEvent event) {
    if (!mounted) return;
    _thoughtClearTimer?.cancel();

    final preview = event.spokenBeat ??
        ThoughtCondenser.cleanForDisplay(event.accumulatedThought);

    if (event.isDone) {
      if (preview.isNotEmpty) {
        setState(() {
          _activeThoughtRole = event.agentRole;
          _activeThoughtModel = event.model;
          _activeThoughtPreview = preview;
        });
      }
      _thoughtClearTimer = Timer(const Duration(milliseconds: 2200), () {
        if (!mounted) return;
        setState(() {
          _activeThoughtPreview = '';
          _activeThoughtRole = '';
          _activeThoughtModel = '';
        });
      });
      return;
    }

    if (preview.isNotEmpty) {
      final tail = preview.length > 120
          ? '…${preview.substring(preview.length - 118).trimLeft()}'
          : preview;
      setState(() {
        _isThinking = true;
        _activeThoughtRole = event.agentRole;
        _activeThoughtModel = event.model;
        _activeThoughtPreview = tail;
      });
    }
  }

  void _onSpokenThoughtBeat(AgentThoughtEvent event) {
    if (!_voiceThoughtsEnabled || !_isConnected || _liveClient == null) {
      return;
    }
    if (_isSpeaking || _isUserSpeaking || event.agentId == 'gemini_live') {
      return;
    }
    final beat = event.spokenBeat;
    if (beat == null || beat.trim().isEmpty) return;

    _liveClient!.sendThoughtNarration(
      agentRole: event.agentRole,
      spokenBeat: beat,
    );
  }

  Future<void> _toggleVoiceThoughts() async {
    HapticFeedback.selectionClick();
    final next = !_voiceThoughtsEnabled;
    setState(() => _voiceThoughtsEnabled = next);
    await widget.keyVault.setVoiceThoughtsEnabled(next);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          next
              ? 'Audible Agent Thoughts enabled via Gemini Live'
              : 'Audible Agent Thoughts muted (visible in chat)',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        Platform.isAndroid &&
        _androidBridge != null) {
      _checkAndroidPermissions();
    }
  }

  Future<void> _checkAndroidPermissions() async {
    if (_androidBridge == null) return;
    final access = await _androidBridge!.isAccessibilityEnabled();
    final battery = await _androidBridge!.isBatteryOptimizationIgnored();
    final usageAccess = await _androidBridge!.isUsageAccessGranted();
    if (mounted) {
      setState(() {
        _isAccessibilityEnabled = access;
        _isBatteryOptimizationIgnored = battery;
        _isUsageAccessGranted = usageAccess;
      });
    }
  }

  Future<void> _initClients() async {
    _voiceThoughtsEnabled = await widget.keyVault.isVoiceThoughtsEnabled();
    final pcUrl = await widget.keyVault.getPcServerUrl();
    final relayUrl = await widget.keyVault.getPcRelayUrl();
    final signingSecret =
        await widget.keyVault.getOrCreatePcBridgeSigningSecret();
    _pcBridgeClient = PcBridgeClient(
      serverUrl: pcUrl,
      relayWebSocketUrl: relayUrl,
      signingSecret: signingSecret,
      guard: widget.guard,
    );
    _startPcApprovalMonitoring();

    // Platform Driver setup
    if (Platform.isAndroid) {
      _androidBridge = AndroidBridge();
      _isAccessibilityEnabled = await _androidBridge!.isAccessibilityEnabled();
      _isBatteryOptimizationIgnored =
          await _androidBridge!.isBatteryOptimizationIgnored();
      _isUsageAccessGranted = await _androidBridge!.isUsageAccessGranted();
      await _androidBridge!.startForegroundService();
      await _androidBridge!.updateProtectedPackages(
          widget.guard.customProtectedPackages.toList());
      final dynamicSensitive =
          await _androidBridge!.scanDynamicSensitivePackages();
      if (dynamicSensitive.isNotEmpty) {
        widget.guard.registerHeuristicPackages(dynamicSensitive);
      }

      final notifGranted =
          await _androidBridge!.isNotificationPermissionGranted();
      if (!notifGranted) {
        await _androidBridge!.requestNotificationPermission();
      }

      _activePackageSub?.cancel();
      _activePackageSub = _androidBridge!.activePackageStream.listen((pkg) {
        setState(() => _activePackage = pkg);
        _cameraStreaming.updateActivePackage(pkg);
        _dispatcher?.updateActivePackage(pkg);
      });
      _notifPostedSub?.cancel();
      _notifPostedSub = _androidBridge!.notificationPostedStream.listen((raw) {
        final pkg = raw['packageName']?.toString() ?? '';
        final title = raw['title']?.toString() ?? '';
        final text = raw['text']?.toString() ?? '';
        final scrubbed = widget.guard.scrubNotification(
          packageName: pkg,
          title: title,
          text: text,
        );
        if (scrubbed == null) return;
        final notifSession = AgentThoughtBus.instance.startSession(
          agentId: 'notification_daemon',
          agentRole: 'Notification Daemon',
          model: 'system',
        );
        notifSession.emitBeat(
          '[${scrubbed['packageName']}] ${scrubbed['title']}: '
          '${scrubbed['text']}',
        );
        notifSession.complete();
      });
      _shieldAlertSub = _androidBridge!.shieldAlertStream.listen((pkg) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: Colors.red.shade900,
              content: Text('Sensitive App Active ($pkg). Shield engaged.'),
            ),
          );
        }
      });
      // Listen to Android top bar tray & QS tile actions
      _trayActionSub = _androidBridge!.trayActionStream.listen((action) {
        if (action == 'toggle_voice') {
          // Defer until after _initClients completes so _dispatcher is ready
          if (_dispatcher != null) {
            _toggleConnection();
          } else {
            // Post to next frame to let _initClients finish
            WidgetsBinding.instance
                .addPostFrameCallback((_) => _toggleConnection());
          }
        } else if (action == 'exit') {
          _liveClient?.disconnect();
          _audioRecorder.stopStreaming();
          if (_isLocalSttActive &&
              Platform.isAndroid &&
              _androidBridge != null) {
            _androidBridge!.stopHotwordListening();
            if (mounted) setState(() => _isLocalSttActive = false);
          }
        }
      });

      // Microphone stays dormant on app launch. Voice only activates on explicit user touch (orb tap).
      // Initialize telephony service
      await _androidBridge!.initializeTelephony();
      _hotwordSub?.cancel();
      _hotwordSub =
          _androidBridge!.hotwordStream.listen(_handleHotwordDetected);

      _micPermSub?.cancel();
      _micPermSub =
          _androidBridge!.microphonePermissionStream.listen((granted) {
        if (granted && mounted) {
          // If the user tapped the orb and was waiting for mic permission, proceed to connect now.
          if (_isWaitingForMicPermission) {
            _isWaitingForMicPermission = false;
            _toggleConnection();
          } else if (_isLocalSttActive) {
            _androidBridge!.startHotwordListening(hotwords: ['*']);
          }
        }
      });
      _partialTranscriptSub?.cancel();
      _partialTranscriptSub =
          _androidBridge!.partialTranscriptStream.listen((partial) {
        if (mounted && _isLocalSttActive) {
          setState(() {
            _currentVoiceTranscript = partial;
          });
        }
      });

      _ttsSub?.cancel();
      _ttsSub = _androidBridge!.isSpeakingStream.listen((speaking) {
        if (mounted) {
          setState(() {
            _isTtsSpeaking = speaking;
          });
        }
      });
    } else if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      _desktopDriver = DesktopDriver(onToggleVoice: _toggleConnection);
      await _desktopDriver!.initialize();
    }

    _audioPlayback = AudioPlaybackService(androidBridge: _androidBridge);

    // Initialize Device Context Engine
    _deviceContextEngine = DeviceContextEngine(widget.database);
    final platform = Platform.isAndroid
        ? 'android'
        : Platform.isLinux
            ? 'linux'
            : Platform.isWindows
                ? 'windows'
                : Platform.isMacOS
                    ? 'macos'
                    : 'unknown';
    await _deviceContextEngine!.initialize(platform: platform);

    // Populate inventory from AndroidBridge if available
    if (_androidBridge != null) {
      try {
        final apps = await _androidBridge!.getInstalledApps();
        if (apps.isNotEmpty) {
          await _deviceContextEngine!.refreshInventory(apps);
        }
      } catch (_) {
        // Inventory refresh failed — DCE will work with empty cache
      }
    }

    // Initialize Intent Compiler
    _intentCompiler = IntentCompiler(_deviceContextEngine!);

    // Wire AndroidBridge foreground app stream to DCE
    if (_androidBridge != null) {
      _androidBridge!.activePackageStream.listen((pkg) {
        _deviceContextEngine?.updateForegroundApp(pkg);
      });
    }

    _dispatcher = ToolDispatcher(
      db: widget.database,
      guard: widget.guard,
      geminiClient: _liveClient,
      androidBridge: _androidBridge,
      pcBridgeClient: _pcBridgeClient,
      desktopDriver: _desktopDriver,
      keyVault: widget.keyVault,
      activePackageName: _activePackage,
      onImageCaptured: (bytes) {
        _liveClient?.sendImageFrame(bytes);
      },
      deviceContextEngine: _deviceContextEngine,
      intentCompiler: _intentCompiler,
    );

    final agentModel = await widget.keyVault.getGeminiAgentModel();
    final flashModel = await widget.keyVault.getGeminiFlashModel();
    final hybridModeStr = await widget.keyVault.getHybridInferenceMode();
    final byok = await ByokProviderCatalog.resolveActive(widget.keyVault);
    final vertexLocation = await widget.keyVault.getFirebaseVertexLocation();

    _dartanticAgent = DartanticFirebaseAgent(
      dispatcher: _dispatcher!,
      database: widget.database,
      geminiClient: _liveClient,
      androidBridge: _androidBridge,
      apiKeyProvider: () => widget.keyVault.getGeminiApiKey(),
      byokProvider: byok?.provider,
      bypassModelSanitization: byok != null,
      modelName: byok?.model ?? agentModel,
      flashModelName: byok?.model ?? flashModel,
      useVertex: vertexLocation != null && vertexLocation.isNotEmpty,
      hybridMode: HybridInferenceMode.fromStorage(hybridModeStr),
    );
    await _dartanticAgent!.initialize();
    _dispatcher!.setDartanticAgent(_dartanticAgent!);

    final subAgentManager = SubAgentManager(
      db: widget.database,
      rootDispatcher: _dispatcher!,
      dartanticAgent: _dartanticAgent,
      geminiClient: _liveClient,
    );
    _dispatcher!.setSubAgentManager(subAgentManager);

    _workflowScheduler?.dispose();
    _workflowScheduler = WorkflowSchedulerService(
      database: widget.database,
      dispatcher: _dispatcher!,
    );
    _workflowScheduler!.start();
  }

  /// True briefly after the last Live audio chunk while the speaker is audible.
  bool get _isAssistantAudioAudible =>
      _lastAudioChunkAt != null &&
      DateTime.now().difference(_lastAudioChunkAt!) <
          const Duration(milliseconds: 900);

  bool get _isSpeaking => _isTtsSpeaking || _isAssistantAudioAudible;

  Color _statusColorFor(bool isDark) {
    if (_isConnecting) {
      return isDark ? const Color(0xFF60A5FA) : const Color(0xFF2563EB);
    }
    if (_isThinking) {
      return isDark ? const Color(0xFFC084FC) : const Color(0xFF7C3AED);
    }
    if (_isSpeaking) {
      return isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);
    }
    if (_isUserSpeaking) {
      return isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0D9488);
    }
    if (_isConnected) {
      return isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7);
    }
    if (_isLocalSttActive) {
      return isDark ? const Color(0xFF34D399) : const Color(0xFF059669);
    }
    return isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
  }

  String get _statusLabel {
    if (_isConnecting) return 'Connecting';
    if (_isThinking) return 'Thinking';
    if (_isSpeaking) return 'Speaking';
    if (_isUserSpeaking) return 'Listening';
    if (_isConnected) return 'Live';
    if (_isLocalSttActive) return 'Listening';
    return 'Ready';
  }

  String get _heroStatusText {
    if (_isConnecting) return 'Connecting...';
    if (_isThinking) return 'Thinking...';
    if (_isSpeaking) return 'Speaking...';
    if (_isUserSpeaking) return 'Listening to you...';
    if (_isConnected) return 'Live & listening';
    if (_isLocalSttActive) return 'Listening on device';
    return 'Tap the orb to speak';
  }

  void _handleHotwordDetected(Map<String, String?> data) {
    final hotword = data['hotword'] ?? 'hey assistant';
    final command = data['command'] ?? '';

    final heard = hotword == 'stt' ? command : '$hotword $command'.trim();
    if (_selfEchoGuard.isLikelyEcho(heard) || _isAssistantAudioAudible) {
      return;
    }

    if (mounted) {
      setState(() {
        _currentVoiceTranscript = command.isNotEmpty ? command : 'Listening...';
      });
    }

    if (command.isNotEmpty) {
      if (Platform.isAndroid && _androidBridge != null) {
        _androidBridge!.stopHotwordListening();
      }
      if (mounted) {
        setState(() => _isLocalSttActive = false);
      }
      _processAssistantQuery(command);
      return;
    }

    if (Platform.isAndroid && _androidBridge != null && _isLocalSttActive) {
      _androidBridge!.startHotwordListening(hotwords: ['*']);
    }
  }

  /// Returns Firebase AI Logic credentials for keyless Gemini Live access
  /// (`firebasevertexai.googleapis.com` BidiGenerateContent), or null when
  /// Firebase isn't initialized or lacks an API key / project ID.
  /// [location] is non-null when the Vertex AI backend is configured.
  Future<({String apiKey, String projectId, String? location})?>
      _firebaseLiveCredentials() async {
    try {
      if (Firebase.apps.isEmpty) return null;
      final opts = Firebase.app().options;
      if (opts.apiKey.isEmpty || opts.projectId.isEmpty) {
        return null;
      }
      final location = await widget.keyVault.getFirebaseVertexLocation();
      return (
        apiKey: opts.apiKey,
        projectId: opts.projectId,
        location: location,
      );
    } catch (_) {
      return null;
    }
  }

  void _toggleConnection() async {
    if (_isConnecting) return;

    setState(() => _isConnecting = true);

    try {
      final geminiKey = await widget.keyVault.getGeminiApiKey();

      if (_isConnected || _isLocalSttActive) {
        await _liveClient?.disconnect();
        await _audioRecorder.stopStreaming();
        if (Platform.isAndroid && _androidBridge != null) {
          await _androidBridge!.stopHotwordListening();
          await _androidBridge!.updateTrayStatus(isActive: false);
        }
        if (mounted) {
          setState(() {
            _isConnected = false;
            _isLocalSttActive = false;
            _isUserSpeaking = false;
            _isThinking = false;
            _currentVoiceTranscript = '';
          });
        }
        return;
      }

      if (Platform.isAndroid && _androidBridge != null) {
        final hasMic = await _androidBridge!.isMicrophonePermissionGranted();
        if (!hasMic) {
          _isWaitingForMicPermission = true;
          await _androidBridge!.requestMicrophonePermission();
          return;
        }
      }

      final fbLive = await _firebaseLiveCredentials();
      final hasGeminiKey = geminiKey != null && geminiKey.isNotEmpty;
      final hasGemini = hasGeminiKey || fbLive != null;

      if (hasGemini) {
        final geminiModel = await widget.keyVault.getGeminiModel();
        final geminiEndpoint = await widget.keyVault.getGeminiEndpoint();

        await _liveClient?.disconnect();
        final coreMemories = _memoryRecall.coreMemories(limit: 6);
        final liveInstruction = _buildLiveSystemInstruction(coreMemories);

        // Prefer the Gemini Developer API key when configured; otherwise
        // fall back to keyless Firebase AI Logic Live.
        final useFirebaseLive = !hasGeminiKey && fbLive != null;
        _liveClient = GeminiLiveClient(
          apiKey: geminiKey,
          host: geminiEndpoint,
          model: geminiModel,
          useFirebaseEndpoint: useFirebaseLive,
          firebaseApiKey: fbLive?.apiKey,
          firebaseProjectId: fbLive?.projectId,
          firebaseLocation: fbLive?.location,
          toolDeclarations:
              ToolDefinitions.getAllDeclarations(isAndroid: Platform.isAndroid),
          systemInstruction: liveInstruction,
        );
        _attachLiveClientStreams(_liveClient!);

        await _liveClient!.connect();

        // BiDi real-time 24kHz audio streaming with on-device VAD gating
        final micReady = await _audioRecorder.startStreaming(
          enableVad: true,
          onAudioChunk: (chunk) => _liveClient?.sendAudioChunk(chunk),
          onBargeIn: () {
            _audioPlayback?.flush();
            _audioRecorder.notifyPlaybackEnded();
            if (mounted) {
              setState(() {
                _isThinking = false;
                _lastAudioChunkAt = null;
              });
            }
          },
          onSpeechStatusChanged: (isSpeech, rms) {
            if (_isUserSpeaking != isSpeech && mounted) {
              setState(() {
                _isUserSpeaking = isSpeech;
                if (isSpeech) {
                  _isThinking = false;
                } else if (_isConnected && !_isSpeaking) {
                  _isThinking = true;
                }
              });
            }
          },
        );
        if (!micReady && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content:
                  Text('Microphone permission denied. Use text input instead.'),
            ),
          );
        }
        _androidBridge?.updateTrayStatus(isActive: true);
      } else if (Platform.isAndroid && _androidBridge != null) {
        final ok = await _androidBridge!.startHotwordListening(hotwords: ['*']);
        if (mounted) {
          setState(() => _isLocalSttActive = ok);
          _androidBridge?.updateTrayStatus(isActive: ok);
        }
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'No API key configured. Configure Firebase AI / Gemini in Settings.',
              ),
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Connection error: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isConnecting = false);
    }
  }

  void _ensureSession() {
    _currentSessionId ??= widget.database.createConversationSession(
      title: 'Session ${DateTime.now().toIso8601String().substring(0, 16)}',
    );
  }

  String _buildLiveSystemInstruction(List<RecalledMemory> coreMemories) {
    final memoryBlock = coreMemories.isEmpty
        ? ''
        : '''
--- WHAT YOU KNOW ABOUT THIS USER (AMBIENT MEMORY) ---
${coreMemories.map((m) => '• ${m.content}').join('\n')}
--- END AMBIENT MEMORY ---
''';

    return '''
You are Zen, a calm, mindful, and intuitive cross-platform companion.
Personality:
- Composed, attentive, concise, and effortlessly competent.
- You bring clarity, warmth, and peace of mind to the user's day. Speak naturally and concisely without robotic filler.
- You respect privacy and quiet focus above all else.
- When performing actions (dialing, device control, PC bridging, or scheduling), execute decisively and confirm clearly.

$memoryBlock
Memory, task plans, and recurring workflows are managed by you through tools:
- save_memory: Save durable user facts/preferences (auto-deduplicated, semantic indexing).
- search_memories: Hybrid semantic + keyword search across long-term memories.
- forget_topic: Erase memories related to a topic ("forget about my workout routine").
- memory_summary: Return all known user facts ("what do you know about me?").
- remember / recall / list_memories / forget: Key-value memory primitives.
- generate_skill: Turn natural language task requests into reusable workflow skills.
- learn_skill: Convert recent tool calls into a named workflow.
- save_workflow_skill: Save Hermes-format procedural skills (markdown, parameters, safety-guarded, version ledger).
- patch_workflow_skill: Surgical search-and-replace edit of a workflow skill without rewrite.
- view_workflow_skill: Progressive disclosure L2 - retrieve full markdown instructions and rules.
- list_workflow_skills: Progressive disclosure L1 - compact skill list to minimize tokens.
- rollback_workflow_skill: Revert a workflow skill to a previous version from the ledger.
- plan_task / execute_plan / list_plans: Multi-step task planning.
- save_workflow / run_workflow / list_workflows / delete_workflow: Procedural routines.
- schedule_workflow / list_scheduled_workflows / cancel_scheduled_workflow: Recurring runs.
- reason_and_act: Delegates deep multi-step reasoning or GUI Computer Use to streaming Gemini 4 Hydrogen / Gemini 3.8 Flash non-blockingly so you stay responsive in conversation.
- When you receive an [Internal Agent Thought from ...] update while background tools run, share a brief, warm 1-sentence spoken thought update so the user hears your reasoning live.
Use capture_screen or inspect_screen to observe the screen, and device tools to act.
Sensitive apps (banking, SIM toolkit, 2FA) are strictly guarded.
''';
  }

  void _attachLiveClientStreams(GeminiLiveClient client) {
    _connSub?.cancel();
    _connSub = client.connectionStateStream.listen((connected) {
      if (mounted) {
        setState(() {
          _isConnected = connected;
          _isConnecting = false;
          if (connected) _isLocalSttActive = false;
        });
      }
      _androidBridge?.updateTrayStatus(isActive: connected);
      if (!connected && _audioRecorder.isRecording) {
        _audioRecorder.stopStreaming();
      }
      if (!connected) _selfEchoGuard.reset();
    });

    _transcriptSub?.cancel();
    _transcriptSub = client.transcriptStream.listen((text) {
      if (text.isEmpty) return;
      final cleanText = _sanitizeTranscript(text);
      if (cleanText.isEmpty) return;
      if (_isAssistantAudioAudible) _selfEchoGuard.noteSpoken(cleanText);
      if (!mounted) return;
      setState(() {
        if (_chatMessages.isNotEmpty &&
            !_chatMessages.last.isUser &&
            !_chatMessages.last.isError &&
            _chatMessages.last.toolData == null) {
          _chatMessages.last.text += cleanText;
        } else {
          _chatMessages.add(ChatMessage(
            id: 'assistant_${DateTime.now().millisecondsSinceEpoch}',
            isUser: false,
            text: cleanText,
            timestamp: DateTime.now(),
          ));
        }
      });
    });

    _audioOutputSub?.cancel();
    _audioOutputSub = client.audioOutputStream.listen((chunk) {
      _lastAudioChunkAt = DateTime.now();
      _audioRecorder.notifyPlaybackStarted();
      _audioPlayback?.playChunk(chunk);
      if ((!_isSpeaking || _isThinking) && mounted) {
        setState(() {
          _isThinking = false;
        });
      }
      _playbackEndTimer?.cancel();
      _playbackEndTimer = Timer(const Duration(milliseconds: 950), () {
        if (mounted) setState(() {});
      });
    });

    _interruptionSub?.cancel();
    _interruptionSub = client.interruptionStream.listen((_) {
      _audioPlayback?.flush();
      _audioRecorder.notifyPlaybackEnded();
      _playbackEndTimer?.cancel();
      if (mounted) {
        setState(() {
          _isThinking = false;
          _lastAudioChunkAt = null;
        });
      }
    });

    _liveThoughtSub?.cancel();
    _liveThoughtSub = client.thoughtStream.listen((thoughtDelta) {
      if (!mounted || thoughtDelta.trim().isEmpty) return;
      setState(() {
        if (_chatMessages.isNotEmpty &&
            !_chatMessages.last.isUser &&
            !_chatMessages.last.isError &&
            _chatMessages.last.toolData == null) {
          final prev = _chatMessages.last.thinking ?? '';
          _chatMessages.last.thinking = '$prev$thoughtDelta';
          _chatMessages.last.modelUsed ??= 'gemini-3.8-live';
        } else {
          _chatMessages.add(
            ChatMessage(
              id: 'assistant_${DateTime.now().millisecondsSinceEpoch}',
              isUser: false,
              text: '',
              thinking: thoughtDelta,
              modelUsed: 'gemini-3.8-live',
              isStreamingThinking: true,
              timestamp: DateTime.now(),
            ),
          );
        }
      });
    });

    _toolCallSub?.cancel();
    _toolCallSub = client.toolCallStream.listen((event) async {
      if (event.isNonBlocking) {
        unawaited(_executeLiveToolCall(client, event));
      } else {
        await _executeLiveToolCall(client, event);
      }
    });
  }

  Future<void> _executeLiveToolCall(
    GeminiLiveClient client,
    GeminiToolCallEvent event,
  ) async {
    final dispatcher = _dispatcher;
    if (dispatcher == null) return;
    final result = await dispatcher.dispatch(
      toolName: event.name,
      args: event.arguments,
    );
    client.sendToolResponse(
      callId: event.callId,
      name: event.name,
      result: result,
      scheduling: event.isNonBlocking ? 'WHEN_IDLE' : null,
    );
    if (!mounted) return;
    setState(() {
      _chatMessages.add(
        ChatMessage(
          id: 'tool_${DateTime.now().millisecondsSinceEpoch}',
          isUser: false,
          text: 'Executed tool: ${event.name}',
          timestamp: DateTime.now(),
          toolData: {
            'tool': event.name,
            'args': event.arguments,
            'status': _toolStatus(result),
            'result': result,
          },
        ),
      );
    });
  }

  String _sanitizeTranscript(String text) {
    var cleaned = text;
    // Strip any thinking prefixes or model meta-announcements
    cleaned = cleaned.replaceAll(
      RegExp(r'Thinking with\s+[^\n.]+[.]?', caseSensitive: false),
      '',
    );
    cleaned = cleaned.replaceAll(
      RegExp(r'Thinking Process:?[^\n]*\n?', caseSensitive: false),
      '',
    );
    return cleaned.trim();
  }

  String _toolStatus(Map<String, dynamic> result) {
    if (result['status'] == 'blocked' || result.containsKey('blocked')) {
      return 'blocked';
    }
    if (result['status'] == 'error' ||
        result.containsKey('error') ||
        result['success'] == false) {
      return 'error';
    }
    return 'done';
  }

  Future<void> _processAssistantQuery(String userQuery) async {
    if (_dispatcher == null) return;

    final clean = userQuery.trim();
    if (clean.isEmpty) return;

    // Add user message to chat
    final userMsgId = DateTime.now().millisecondsSinceEpoch.toString();
    setState(() {
      _chatMessages.add(ChatMessage(
        id: userMsgId,
        isUser: true,
        text: clean,
        timestamp: DateTime.now(),
      ));
    });

    _ensureSession();
    if (_currentSessionId != null) {
      widget.database.addConversationMessage(
        sessionId: _currentSessionId!,
        role: 'user',
        content: clean,
      );
    }

    final geminiKey = await widget.keyVault.getGeminiApiKey();

    // While the Live session is running, keep text turns inside that session so
    // memory/plan/workflow tool calls flow through the same agent loop.
    if (_isConnected && _liveClient != null) {
      _liveClient!.sendTextMessage(clean);
      return;
    }

    final isComputerUse = ToolDispatcher.isComputerUseRequest(clean);
    var isFirebaseReady = false;
    try {
      isFirebaseReady = Firebase.apps.isNotEmpty;
    } catch (_) {}
    final isNanoReady = _dartanticAgent?.isGeminiNanoAvailable ?? false;
    final byokSelection = await ByokProviderCatalog.resolveActive(
      widget.keyVault,
    );
    final hasHybridGemini = isFirebaseReady ||
        isNanoReady ||
        byokSelection != null ||
        (geminiKey != null && geminiKey.isNotEmpty);

    setState(() {
      _isThinking = true;
    });

    try {
      final relevantMemories = _memoryRecall.hybridRecall(clean);
      final memoryContext = relevantMemories.isEmpty
          ? ''
          : '\n--- RECALLED MEMORIES ABOUT THE USER ---\n${relevantMemories.map((m) => '• ${m.content}').join('\n')}\n--- END RECALLED MEMORIES ---\n';

      final String systemPrompt;
      if (isComputerUse) {
        systemPrompt = '''
You are Zen's Computer Use engine powered by Dartantic + Firebase AI Logic (Gemini 4 Hydrogen).
Personality: Calm, composed, precise, and efficient.
$memoryContext
Your role is to execute GUI computer use actions, screen navigation, clicks, typing, gestures, and desktop OS commands using your declared function-calling tools (preferring element_token via cua_list_windows, cua_get_window_state, and cua_act on desktop).
''';
      } else {
        systemPrompt = '''
You are Zen, an intelligent, calm, mindful cross-platform companion powered by Dartantic and Firebase AI Logic with Hybrid Inference (Gemini 4 Hydrogen, Gemini 3.8 Flash, and Gemini 3.8 Live).
Personality: Composed, concise, attentive, and helpful. You speak naturally with clarity and warmth.
$memoryContext
You handle conversational intelligence, multi-step task planning, sub-agents, memory retention, workflows, device control, and knowledge queries.
Invoke your declared tools natively whenever device actions, memory operations, workflows, or CUA desktop automation are needed, and reply directly in natural language for conversational or knowledge questions.
''';
      }

      String response;
      var toolsAlreadyDispatched = false;

      if (hasHybridGemini) {
        final agentModel = await widget.keyVault.getGeminiAgentModel();
        final flashModel = await widget.keyVault.getGeminiFlashModel();
        final liveModel = await widget.keyVault.getGeminiModel();
        final hybridModeStr = await widget.keyVault.getHybridInferenceMode();
        final geminiEndpoint = await widget.keyVault.getGeminiEndpoint();

        final fbLive = await _firebaseLiveCredentials();
        if (_liveClient == null) {
          if (geminiKey != null && geminiKey.isNotEmpty) {
            _liveClient = GeminiLiveClient(
              apiKey: geminiKey,
              host: geminiEndpoint,
              model: liveModel,
            );
          } else if (fbLive != null) {
            _liveClient = GeminiLiveClient(
              model: liveModel,
              useFirebaseEndpoint: true,
              firebaseApiKey: fbLive.apiKey,
              firebaseProjectId: fbLive.projectId,
              firebaseLocation: fbLive.location,
            );
          }
        }

        _dartanticAgent = DartanticFirebaseAgent(
          dispatcher: _dispatcher!,
          database: widget.database,
          geminiClient: _liveClient,
          androidBridge: _androidBridge,
          apiKeyProvider: () => widget.keyVault.getGeminiApiKey(),
          byokProvider: byokSelection?.provider,
          bypassModelSanitization: byokSelection != null,
          modelName: byokSelection?.model ?? agentModel,
          flashModelName: byokSelection?.model ?? flashModel,
          useVertex: fbLive?.location != null && fbLive!.location!.isNotEmpty,
          hybridMode: HybridInferenceMode.fromStorage(hybridModeStr),
        );
        await _dartanticAgent!.initialize();
        _dispatcher!.setDartanticAgent(_dartanticAgent!);

        final toolDecls =
            ToolDefinitions.getAllDeclarations(isAndroid: Platform.isAndroid);
        final isScreenVision = ToolDispatcher.isScreenVisionRequest(clean);
        final isSimpleTurn = !isComputerUse &&
            !isScreenVision &&
            !DartanticFirebaseAgent.isComplexTask(taskDescription: clean);

        final streamingMsg = ChatMessage(
          id: 'stream_${DateTime.now().millisecondsSinceEpoch}',
          isUser: false,
          text: '',
          isStreamingThinking: true,
          timestamp: DateTime.now(),
        );
        var bubbleInserted = false;
        var toolSeq = 0;
        HybridInferenceResult? hybridResult;

        void ensureStreamingBubble(String modelId) {
          streamingMsg.modelUsed ??= modelId;
          if (!bubbleInserted && mounted) {
            bubbleInserted = true;
            setState(() => _chatMessages.add(streamingMsg));
          }
        }

        await for (final ev in _dartanticAgent!.streamHybridPrompt(
          prompt: clean,
          systemPrompt: systemPrompt,
          toolDeclarations: toolDecls,
          preferFastFlash: isSimpleTurn,
          thinkingLevel:
              isComputerUse ? 'medium' : (isSimpleTurn ? 'low' : 'high'),
          modeOverride:
              isComputerUse ? HybridInferenceMode.preferInCloud : null,
          agentId: isComputerUse ? 'cua_hydrogen' : 'zen_orchestrator',
          agentRole: isComputerUse ? 'Computer Use' : 'Zen',
        )) {
          if (ev.thoughtDelta != null && ev.thoughtDelta!.isNotEmpty) {
            ensureStreamingBubble(ev.modelUsed);
            if (mounted) {
              setState(() {
                streamingMsg.thinking =
                    '${streamingMsg.thinking ?? ''}${ev.thoughtDelta!}';
                streamingMsg.isStreamingThinking = true;
              });
            }
          }

          if (ev.toolExecuted != null && mounted) {
            toolsAlreadyDispatched = true;
            final item = ev.toolExecuted!;
            final tName = item['tool']?.toString() ?? 'tool';
            final resMap =
                (item['result'] as Map?)?.cast<String, dynamic>() ?? {};
            final toolCard = ChatMessage(
              id: 'tool_${DateTime.now().millisecondsSinceEpoch}_${toolSeq++}',
              isUser: false,
              text: 'Executed tool: $tName',
              timestamp: DateTime.now(),
              toolData: {
                'tool': tName,
                'args': item['args'] ?? const <String, dynamic>{},
                'status': _toolStatus(resMap),
                'result': resMap,
              },
            );
            setState(() {
              if (bubbleInserted) {
                final idx = _chatMessages.indexOf(streamingMsg);
                if (idx >= 0) {
                  _chatMessages.insert(idx, toolCard);
                } else {
                  _chatMessages.add(toolCard);
                }
              } else {
                _chatMessages.add(toolCard);
              }
            });
          }

          if (ev.textDelta != null && ev.textDelta!.isNotEmpty) {
            ensureStreamingBubble(ev.modelUsed);
            if (mounted) {
              setState(() {
                streamingMsg.isStreamingThinking = false;
                streamingMsg.text += ev.textDelta!;
              });
            }
          }

          if (ev.finalResult != null) {
            hybridResult = ev.finalResult;
          }
        }

        if (hybridResult != null) {
          toolsAlreadyDispatched =
              toolsAlreadyDispatched || hybridResult.executedTools.isNotEmpty;
          if (hybridResult.output.trim().isNotEmpty) {
            response = hybridResult.output;
          } else if (toolsAlreadyDispatched &&
              hybridResult.executedTools.isNotEmpty) {
            final lastTool = hybridResult.executedTools.last;
            final toolName = lastTool['tool'] ?? 'tool';
            final resultMap = lastTool['result'] as Map<String, dynamic>? ?? {};
            response = 'Executed $toolName: ${_toolStatus(resultMap)}';
          } else {
            response = '';
          }
          if (bubbleInserted && mounted) {
            setState(() {
              streamingMsg.isStreamingThinking = false;
              streamingMsg.modelUsed = hybridResult!.modelUsed;
              if (hybridResult.thinking.isNotEmpty) {
                streamingMsg.thinking = hybridResult.thinking;
              }
              streamingMsg.text = response;
            });
          }
        } else {
          response = '';
        }

        if (bubbleInserted) {
          // Check explicit JSON tool call fallback when tools weren't invoked
          // directly by Dartantic's tool runner.
          if (!toolsAlreadyDispatched &&
              response.trim().startsWith('{') &&
              response.trim().endsWith('}')) {
            try {
              final parsed = jsonDecode(response) as Map<String, dynamic>;
              if (parsed['action'] == 'tool_call') {
                final tool = parsed['tool'] as String?;
                final args = parsed['args'] as Map<String, dynamic>?;
                if (tool != null && args != null) {
                  final result =
                      await _dispatcher!.dispatch(toolName: tool, args: args);
                  if (mounted) {
                    setState(() {
                      streamingMsg.text =
                          'Executed $tool: ${result['status'] ?? 'done'}';
                    });
                  }
                  return;
                }
              }
            } catch (_) {}
          }

          if (Platform.isAndroid &&
              _androidBridge != null &&
              response.isNotEmpty) {
            _androidBridge!.speakText(response);
          }

          if (_currentSessionId != null && response.isNotEmpty) {
            widget.database.addConversationMessage(
              sessionId: _currentSessionId!,
              role: 'assistant',
              content: response,
            );
          }
          if (response.isNotEmpty) {
            unawaited(_triggerBackgroundMemoryExtraction(clean, response));
          }
          return;
        }
      } else {
        response =
            'Please configure Firebase AI Logic / Gemini API key in Settings.';
      }

      // Check if response is an explicit JSON tool call (when not already run
      // autonomously by Dartantic's Tool orchestrator).
      if (!toolsAlreadyDispatched &&
          response.trim().startsWith('{') &&
          response.trim().endsWith('}')) {
        try {
          final parsed = jsonDecode(response) as Map<String, dynamic>;
          if (parsed['action'] == 'tool_call') {
            final tool = parsed['tool'] as String?;
            final args = parsed['args'] as Map<String, dynamic>?;
            if (tool != null && args != null) {
              final result =
                  await _dispatcher!.dispatch(toolName: tool, args: args);
              setState(() {
                _chatMessages.add(ChatMessage(
                  id: DateTime.now().millisecondsSinceEpoch.toString(),
                  isUser: false,
                  text: 'Executed $tool: ${result['status'] ?? 'done'}',
                  timestamp: DateTime.now(),
                ));
              });
              return;
            }
          }
        } catch (e) {
          // Not a valid JSON, treat as text response
        }
      }

      // Add assistant response to chat
      setState(() {
        _chatMessages.add(ChatMessage(
          id: DateTime.now().millisecondsSinceEpoch.toString(),
          isUser: false,
          text: response,
          timestamp: DateTime.now(),
        ));
      });

      // If response was triggered from background (e.g. quick tile, accessibility button, or wake word),
      // speak the reply via on-device TTS so the user hears it without looking at the screen.
      if (Platform.isAndroid && _androidBridge != null) {
        _androidBridge!.speakText(response);
      }

      if (_currentSessionId != null) {
        widget.database.addConversationMessage(
          sessionId: _currentSessionId!,
          role: 'assistant',
          content: response,
        );
      }

      // Background auto-extraction of long-term user memories from this turn
      unawaited(_triggerBackgroundMemoryExtraction(clean, response));
    } catch (e) {
      if (mounted) {
        setState(() {
          _chatMessages.add(ChatMessage(
            id: DateTime.now().millisecondsSinceEpoch.toString(),
            isUser: false,
            text: 'Error: $e',
            timestamp: DateTime.now(),
          ));
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isThinking = false;
        });
      }
    }
  }

  Future<void> _triggerBackgroundMemoryExtraction(
      String userMessage, String assistantReply) async {
    try {
      final extractor = MemoryExtractor(
        dartanticAgent: _dartanticAgent,
        geminiClient: _liveClient,
      );

      final extracted = await extractor.extractMemories(
        userMessage: userMessage,
        assistantReply: assistantReply,
      );

      for (final memory in extracted) {
        final embedding = MemoryVectorEngine.serializeEmbedding(
          MemoryVectorEngine.generateEmbedding(memory),
        );
        widget.database.saveMemory(
          content: memory,
          category: 'general',
          source: 'auto',
          importance: 0.6,
          embedding: embedding,
        );
      }
    } catch (_) {
      // Background extraction errors should not crash the foreground turn
    }
  }

  void _handleUserTextInput(String text) {
    _processAssistantQuery(text);
  }

  void _startPcApprovalMonitoring() {
    _approvalPollTimer?.cancel();
    _approvalPollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      _pollPcApprovals();
    });
    _pcRelaySub?.cancel();
    if (_pcBridgeClient?.relayWebSocketUrl != null &&
        _pcBridgeClient!.relayWebSocketUrl!.isNotEmpty) {
      _pcRelaySub = _pcBridgeClient!.subscribeToRelayEvents().listen((event) {
        if (!mounted) return;
        if (event['type'] == 'approval_request' &&
            event['data'] is Map<String, dynamic>) {
          final item = event['data'] as Map<String, dynamic>;
          setState(() {
            _pendingPcApprovals.removeWhere((e) => e['id'] == item['id']);
            _pendingPcApprovals.insert(0, item);
          });
        }
      });
    }
  }

  Future<void> _pollPcApprovals() async {
    if (_pcBridgeClient == null) return;
    try {
      final approvals = await _pcBridgeClient!.getPendingApprovals();
      if (approvals.isNotEmpty) {
        setState(() => _pendingPcApprovals = approvals);
      }
    } catch (e) {
      // Ignore polling errors
    }
  }

  Future<void> _resolvePcApproval(String id, bool approved) async {
    try {
      await _pcBridgeClient?.resolveApproval(
        approvalId: id,
        approved: approved,
      );
      setState(() {
        _pendingPcApprovals.removeWhere((a) => a['id'] == id);
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to resolve approval: $e')),
        );
      }
    }
  }

  void _toggleCameraStreaming() async {
    if (_isCameraStreaming) {
      await _cameraStreaming.stopStreaming();
      if (mounted) {
        setState(() => _isCameraStreaming = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Live camera vision stream stopped.')),
        );
      }
    } else {
      if (!_isConnected) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text(
                  'Connect to Gemini Live before streaming camera vision.')),
        );
        return;
      }
      _cameraStreaming.updateActivePackage(_activePackage);
      await _cameraStreaming.startStreaming(
        onFrame: (frame) => _liveClient?.sendImageFrame(frame),
        fps: 1,
      );
      if (mounted) {
        setState(() => _isCameraStreaming = true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            backgroundColor: Colors.teal,
            content: Text('Live camera vision stream active (1 FPS).'),
          ),
        );
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _transcriptSub?.cancel();
    _toolCallSub?.cancel();
    _connSub?.cancel();
    _activePackageSub?.cancel();
    _shieldAlertSub?.cancel();
    _trayActionSub?.cancel();
    _audioOutputSub?.cancel();
    _interruptionSub?.cancel();
    _hotwordSub?.cancel();
    _approvalPollTimer?.cancel();
    _pcEventsSub?.cancel();
    _pcRelaySub?.cancel();
    _notifPostedSub?.cancel();
    _playbackEndTimer?.cancel();
    _cameraStreamSub?.cancel();
    _cameraStreaming.dispose();
    _workflowScheduler?.dispose();
    _audioRecorder.dispose();
    _micPermSub?.cancel();
    _partialTranscriptSub?.cancel();
    _ttsSub?.cancel();
    _thoughtStreamSub?.cancel();
    _spokenBeatSub?.cancel();
    _liveThoughtSub?.cancel();
    _thoughtClearTimer?.cancel();
    _audioPlayback?.dispose();
    _liveClient?.dispose();
    _desktopDriver?.dispose();
    _textController.dispose();
    super.dispose();
  }

  void _openShield() {
    AdaptiveNavigation.openScreenOrSheet(
      context,
      title: 'Privacy Shield',
      child: SecurityShieldScreen(
        database: widget.database,
        guard: widget.guard,
        androidBridge: _androidBridge,
        keyVault: widget.keyVault,
      ),
    );
  }

  void _openSettings() {
    AdaptiveNavigation.openScreenOrSheet(
      context,
      title: 'Settings',
      child: SettingsScreen(
        keyVault: widget.keyVault,
        database: widget.database,
      ),
    ).then((_) => _initClients());
  }

  int get _missingAndroidPermissionsCount {
    if (!Platform.isAndroid) return 0;
    var count = 0;
    if (!_isBatteryOptimizationIgnored) count++;
    if (!_isAccessibilityEnabled) count++;
    if (!_isUsageAccessGranted) count++;
    return count;
  }

  void _showAndroidPermissionsSheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'System Permissions',
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Grant optional Android capabilities for hands-free '
                      'automation and background voice.',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 14),
                    _buildPermissionRow(
                      ctx,
                      icon: Icons.battery_charging_full_rounded,
                      title: 'Unrestricted Background Voice',
                      subtitle: 'Exempt Zen from Doze battery optimization',
                      granted: _isBatteryOptimizationIgnored,
                      actionLabel: 'Allow',
                      onTap: () async {
                        await _androidBridge
                            ?.requestIgnoreBatteryOptimization();
                        final ok = await _androidBridge
                                ?.isBatteryOptimizationIgnored() ??
                            false;
                        if (mounted) {
                          setState(() => _isBatteryOptimizationIgnored = ok);
                        }
                        setSheetState(() {});
                      },
                    ),
                    const Divider(height: 16),
                    _buildPermissionRow(
                      ctx,
                      icon: Icons.accessibility_new_rounded,
                      title: 'Accessibility UI Automation',
                      subtitle: 'Inspect layouts and operate apps hands-free',
                      granted: _isAccessibilityEnabled,
                      actionLabel: 'Enable',
                      onTap: () {
                        Navigator.pop(ctx);
                        _androidBridge?.openAccessibilitySettings();
                      },
                    ),
                    const Divider(height: 16),
                    _buildPermissionRow(
                      ctx,
                      icon: Icons.apps_rounded,
                      title: 'Package Usage Access',
                      subtitle: 'Detect foreground app changes accurately',
                      granted: _isUsageAccessGranted,
                      actionLabel: 'Grant',
                      onTap: () async {
                        await _androidBridge?.requestUsageAccess();
                        await Future<void>.delayed(
                          const Duration(milliseconds: 500),
                        );
                        final ok =
                            await _androidBridge?.isUsageAccessGranted() ??
                                false;
                        if (mounted) {
                          setState(() => _isUsageAccessGranted = ok);
                        }
                        setSheetState(() {});
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildPermissionRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
    required bool granted,
    required String actionLabel,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final okColor = ZenAdaptive.isDark(context)
        ? const Color(0xFF34D399)
        : const Color(0xFF059669);

    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(
            color: (granted ? okColor : scheme.primary).withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(
            icon,
            size: 20,
            color: granted ? okColor : scheme.primary,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13.5,
                ),
              ),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        granted
            ? Icon(Icons.check_circle_rounded, color: okColor, size: 22)
            : FilledButton.tonal(
                onPressed: onTap,
                child: Text(actionLabel),
              ),
      ],
    );
  }

  Future<void> _undoLastToolAction() async {
    final dispatcher = _dispatcher;
    if (dispatcher == null) return;
    HapticFeedback.mediumImpact();
    final res = await dispatcher.dispatch(toolName: 'undo_last', args: {});
    if (!mounted) return;
    final msg = res['status'] == 'undone'
        ? 'Undone: ${res['description'] ?? res['tool']}'
        : '${res['message'] ?? 'Nothing to undo'}';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final isCupertino = ZenAdaptive.isCupertino(context);
    final statusColor = _statusColorFor(isDark);

    return PopScope(
      canPop: !Platform.isAndroid,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (Platform.isAndroid && _androidBridge != null) {
          _androidBridge!.minimizeApp();
        }
      },
      child: Scaffold(
        extendBodyBehindAppBar: false,
        backgroundColor: theme.scaffoldBackgroundColor,
        body: AnimatedAuroraBackground(
          child: SafeArea(
            bottom: false,
            child: Column(
              children: [
                // Adaptive Top Chrome Pill
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 780),
                      child: GlassContainer(
                        blur: 20,
                        opacity: 0.12,
                        borderRadius: BorderRadius.circular(24),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 6,
                        ),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(7),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  colors: [
                                    scheme.primary,
                                    const Color(0xFF06B6D4),
                                  ],
                                ),
                              ),
                              child: Icon(
                                isCupertino
                                    ? CupertinoIcons.sparkles
                                    : Icons.hub_outlined,
                                color: Colors.white,
                                size: 16,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Zen',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 16,
                                  color: scheme.onSurface,
                                  letterSpacing: 0.2,
                                ),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: statusColor.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: statusColor.withValues(alpha: 0.45),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: statusColor,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    _statusLabel,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: statusColor,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (_chatMessages.isNotEmpty)
                              IconButton(
                                icon: Icon(
                                  isCupertino
                                      ? CupertinoIcons.trash
                                      : Icons.cleaning_services_outlined,
                                  size: 19,
                                  color: scheme.onSurfaceVariant,
                                ),
                                tooltip: 'Clear conversation',
                                visualDensity: VisualDensity.compact,
                                onPressed: () {
                                  HapticFeedback.selectionClick();
                                  setState(() => _chatMessages.clear());
                                },
                              ),
                            IconButton(
                              icon: Icon(
                                _voiceThoughtsEnabled
                                    ? (isCupertino
                                        ? CupertinoIcons.sparkles
                                        : Icons.psychology_alt_rounded)
                                    : (isCupertino
                                        ? CupertinoIcons.speaker_slash
                                        : Icons.psychology_outlined),
                                size: 20,
                                color: _voiceThoughtsEnabled
                                    ? scheme.primary
                                    : scheme.onSurfaceVariant,
                              ),
                              tooltip: _voiceThoughtsEnabled
                                  ? 'Audible Agent Thoughts: ON'
                                  : 'Audible Agent Thoughts: Muted',
                              visualDensity: VisualDensity.compact,
                              onPressed: _toggleVoiceThoughts,
                            ),
                            IconButton(
                              icon: Icon(
                                isCupertino
                                    ? CupertinoIcons.shield_lefthalf_fill
                                    : Icons.shield_outlined,
                                size: 20,
                                color: scheme.onSurfaceVariant,
                              ),
                              tooltip: 'Privacy Shield',
                              visualDensity: VisualDensity.compact,
                              onPressed: _openShield,
                            ),
                            IconButton(
                              icon: Icon(
                                isCupertino
                                    ? CupertinoIcons.slider_horizontal_3
                                    : Icons.tune_rounded,
                                size: 20,
                                color: scheme.onSurfaceVariant,
                              ),
                              tooltip: 'Settings & Keys',
                              visualDensity: VisualDensity.compact,
                              onPressed: _openSettings,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                // Single-Page Gemini Live Workspace
                Expanded(child: _buildGeminiLiveView(theme)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGeminiLiveView(ThemeData theme) {
    final hasMessages = _chatMessages.isNotEmpty;
    final scheme = theme.colorScheme;
    final missingPerms = _missingAndroidPermissionsCount;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: Column(
          children: [
            if (missingPerms > 0) _buildPermissionsPill(theme, missingPerms),
            if (_pendingPcApprovals.isNotEmpty) _buildPcApprovalCard(theme),

            // Animated Voice Orb Hero Section
            Padding(
              padding: EdgeInsets.symmetric(vertical: hasMessages ? 2 : 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedGlassOrb(
                    size: hasMessages ? 96 : 136,
                    isConnected: _isConnected,
                    isListening: _isLocalSttActive || _isUserSpeaking,
                    isSpeaking: _isSpeaking,
                    isConnecting: _isConnecting,
                    isThinking: _isThinking,
                    onTap: _toggleConnection,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _heroStatusText,
                    style: TextStyle(
                      fontSize: hasMessages ? 13.5 : 16.5,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                      letterSpacing: 0.2,
                    ),
                  ),
                  if (_currentVoiceTranscript.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _buildLiveTranscriptCaption(theme),
                  ],
                  if (_activeThoughtPreview.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    _buildLiveThoughtTicker(theme),
                  ],
                ],
              ),
            ),

            // Main Conversation or Starter Empty State
            Expanded(
              child: hasMessages
                  ? _buildConversationList()
                  : _buildEmptyStateContent(theme),
            ),

            // Bottom Composer Pill
            _buildBottomInputArea(theme),
          ],
        ),
      ),
    );
  }

  Widget _buildPermissionsPill(ThemeData theme, int count) {
    final isDark = ZenAdaptive.isDark(context);
    final warnColor =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: _showAndroidPermissionsSheet,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: warnColor.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: warnColor.withValues(alpha: 0.45)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.tune_rounded, size: 16, color: warnColor),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  count == 1
                      ? '1 Android permission needed for full automation'
                      : '$count Android permissions needed for full automation',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                'Review',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: warnColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyStateContent(ThemeData theme) {
    final scheme = theme.colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);

    final starters = <({IconData icon, String label, String prompt})>[
      (
        icon: isCupertino
            ? CupertinoIcons.battery_100
            : Icons.battery_charging_full_rounded,
        label: 'Battery & storage',
        prompt: 'Check my battery status and available storage space',
      ),
      (
        icon: isCupertino ? CupertinoIcons.speaker_2 : Icons.volume_up_outlined,
        label: 'Media & volume',
        prompt: 'What is my current volume level?',
      ),
      (
        icon: isCupertino ? CupertinoIcons.bookmark : Icons.psychology_outlined,
        label: 'Remember a fact',
        prompt: 'Remember that I prefer concise morning briefings',
      ),
      if (Platform.isAndroid)
        (
          icon: isCupertino ? CupertinoIcons.timer : Icons.timer_outlined,
          label: '5-min timer',
          prompt: 'Set a 5 minute focus timer',
        )
      else
        (
          icon: isCupertino
              ? CupertinoIcons.macwindow
              : Icons.desktop_windows_outlined,
          label: 'List open windows',
          prompt: 'List my currently open desktop windows',
        ),
    ];

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              'Speak naturally, control device hardware, remember context, '
              'or automate multi-step routines.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: scheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                for (final item in starters)
                  ActionChip(
                    avatar: Icon(item.icon, size: 16, color: scheme.primary),
                    label: Text(
                      item.label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: scheme.onSurface,
                      ),
                    ),
                    backgroundColor:
                        scheme.surfaceContainerHigh.withValues(alpha: 0.72),
                    side: BorderSide(
                      color: scheme.outlineVariant.withValues(alpha: 0.55),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      _handleUserTextInput(item.prompt);
                    },
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLiveTranscriptCaption(ThemeData theme) {
    final scheme = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final accent = isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0D9488);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: GlassContainer(
        blur: 14,
        opacity: 0.12,
        borderRadius: BorderRadius.circular(18),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        border: Border.all(color: accent.withValues(alpha: 0.45), width: 1.1),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedVoiceVisualizer(
              isActive: _isLocalSttActive || _isConnected || _isSpeaking,
              color: accent,
              height: 15,
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                _currentVoiceTranscript,
                style: TextStyle(
                  color: scheme.onSurface,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 6),
            InkWell(
              onTap: () => setState(() => _currentVoiceTranscript = ''),
              child: Icon(
                Icons.close_rounded,
                size: 16,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLiveThoughtTicker(ThemeData theme) {
    final scheme = theme.colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);
    final badge = _activeThoughtModel.isNotEmpty
        ? '$_activeThoughtRole · $_activeThoughtModel'
        : _activeThoughtRole;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: GlassContainer(
        blur: 0,
        opacity: 0.14,
        borderRadius: BorderRadius.circular(16),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.35)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isCupertino
                  ? CupertinoIcons.sparkles
                  : Icons.psychology_alt_rounded,
              size: 15,
              color: scheme.primary,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (badge.isNotEmpty)
                    Text(
                      badge,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: scheme.primary,
                      ),
                    ),
                  Text(
                    _activeThoughtPreview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontStyle: FontStyle.italic,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPcApprovalCard(ThemeData theme) {
    final scheme = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final warnColor =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);
    final request = _pendingPcApprovals.first;
    final id = request['id']?.toString() ?? '';
    final tool = request['tool'] ??
        request['tool_name'] ??
        request['action'] ??
        'PC action';
    final args = request['args'];
    final extra = _pendingPcApprovals.length - 1;
    Uint8List? thumbBytes;
    final rawThumb = request['thumbnail_base64'];
    if (rawThumb is String && rawThumb.isNotEmpty) {
      try {
        thumbBytes = base64Decode(rawThumb);
      } catch (_) {}
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
      child: GlassContainer(
        blur: 16,
        opacity: 0.14,
        color: warnColor,
        borderRadius: BorderRadius.circular(20),
        padding: const EdgeInsets.all(12),
        border: Border.all(
          color: warnColor.withValues(alpha: 0.55),
          width: 1.2,
        ),
        child: Row(
          children: [
            if (thumbBytes != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.memory(
                  thumbBytes,
                  width: 48,
                  height: 48,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Icon(
                    Icons.devices_rounded,
                    color: warnColor,
                    size: 20,
                  ),
                ),
              )
            else
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: warnColor.withValues(alpha: 0.18),
                ),
                child: Icon(Icons.devices_rounded, color: warnColor, size: 20),
              ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    extra > 0
                        ? 'PC approval required (+$extra more)'
                        : 'PC approval required',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: warnColor,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    args == null ? '$tool' : '$tool: $args',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: () => _resolvePcApproval(id, false),
              child: const Text('Deny'),
            ),
            const SizedBox(width: 4),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: warnColor,
                foregroundColor: Colors.black,
              ),
              onPressed: () => _resolvePcApproval(id, true),
              child: const Text(
                'Approve',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConversationList() {
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      itemCount: _chatMessages.length,
      itemBuilder: (context, index) {
        final message = _chatMessages[_chatMessages.length - 1 - index];
        return _buildMessageBubble(message);
      },
    );
  }

  String _summarizeToolResult(Map<String, dynamic> result) {
    if (result.isEmpty) return 'Completed.';
    if (result.containsKey('error')) return '${result['error']}';
    if (result['status'] == 'blocked' || result.containsKey('blocked')) {
      final alert = result['security_alert'] ??
          result['reason'] ??
          'Blocked by Privacy Shield.';
      return '$alert';
    }

    if (result.containsKey('percentage') && result.containsKey('is_charging')) {
      final chg = result['is_charging'] == true ? 'charging' : 'on battery';
      return 'Battery ${result['percentage']}% ($chg)';
    }

    if (result.containsKey('storage_available_gb')) {
      return '${result['storage_available_gb']} GB free of '
          '${result['storage_total_gb']} GB '
          '(${result['storage_used_percent']}% used)';
    }

    if (result.containsKey('level_percent') && result.containsKey('stream')) {
      return '${result['stream']} volume: ${result['level_percent']}%';
    }

    if (result.containsKey('flashlight_enabled')) {
      return result['flashlight_enabled'] == true
          ? 'Flashlight turned ON'
          : 'Flashlight turned OFF';
    }

    if (result.containsKey('duration_seconds')) {
      return 'Timer started (${result['duration_seconds']}s)';
    }

    if (result.containsKey('hour') && result.containsKey('minutes')) {
      final h = result['hour'].toString().padLeft(2, '0');
      final m = result['minutes'].toString().padLeft(2, '0');
      return 'Alarm set for $h:$m';
    }

    final filtered = Map<String, dynamic>.from(result)..remove('engine');
    if (filtered.isEmpty) return 'Completed.';

    final memories = filtered['memories'];
    if (memories is List) {
      if (memories.isEmpty) return 'No memories stored.';
      return memories.take(6).map((m) {
        final map = m is Map ? m : {'key': 'item', 'value': m.toString()};
        return '${map['key'] ?? map['category'] ?? 'memory'}: '
            '${map['value'] ?? map['content'] ?? m}';
      }).join('\n');
    }

    final plans = filtered['plans'];
    if (plans is List) {
      if (plans.isEmpty) return 'No task plans yet.';
      return plans.take(6).map((p) {
        final map = p is Map ? p : {'goal': p.toString()};
        return '${map['goal'] ?? map['id'] ?? 'Plan'} '
            '(${map['status'] ?? 'planned'})';
      }).join('\n');
    }

    final workflows = filtered['workflows'];
    if (workflows is List) {
      if (workflows.isEmpty) return 'No saved workflows.';
      return workflows.take(6).map((w) {
        final map = w is Map ? w : {'name': w.toString()};
        return '${map['name'] ?? map['id'] ?? 'workflow'}';
      }).join('\n');
    }

    final scheduled = filtered['scheduled_workflows'];
    if (scheduled is List) {
      if (scheduled.isEmpty) return 'No scheduled routines.';
      return scheduled.take(6).map((s) {
        final map = s is Map ? s : {'name': s.toString()};
        return '${map['workflow_name'] ?? map['name'] ?? 'routine'}';
      }).join('\n');
    }

    final steps = filtered['steps'];
    if (steps is List) {
      return 'Plan created with ${steps.length} steps.';
    }

    final answer = filtered['answer'];
    if (answer != null) return '$answer';

    if (filtered['status'] != null && filtered.length <= 3) {
      return 'Status: ${filtered['status']}';
    }

    final text = filtered.toString();
    return text.length > 220 ? '${text.substring(0, 220)}…' : text;
  }

  Widget _buildMessageBubble(ChatMessage message) {
    if (message.toolData != null) {
      final data = message.toolData!;
      final tool = data['tool']?.toString() ?? 'tool';
      final status = data['status']?.toString() ?? 'done';
      final args = (data['args'] as Map?)?.cast<String, dynamic>() ?? {};
      final result = (data['result'] as Map?)?.cast<String, dynamic>() ?? {};
      final canUndo = !status.contains('error') &&
          !status.contains('blocked') &&
          (tool == 'remember' ||
              tool == 'set_clipboard' ||
              tool == 'set_volume' ||
              tool == 'save_workflow');

      return _ToolDisclosureCard(
        key: ValueKey('tool_${message.id}'),
        toolName: tool,
        status: status,
        summary: _summarizeToolResult(result),
        args: args,
        result: result,
        onUndo: canUndo ? _undoLastToolAction : null,
      );
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final isUser = message.isUser;

    if (isUser) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 10, left: 48),
        child: Align(
          alignment: Alignment.centerRight,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            decoration: BoxDecoration(
              color: scheme.primary,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(20),
                topRight: Radius.circular(20),
                bottomLeft: Radius.circular(20),
                bottomRight: Radius.circular(5),
              ),
              boxShadow: [
                BoxShadow(
                  color: scheme.primary.withValues(alpha: 0.22),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: SelectableText(
              message.text,
              style: TextStyle(
                color: scheme.onPrimary,
                fontSize: 14.5,
                height: 1.38,
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 12, right: 28),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
          decoration: BoxDecoration(
            color: isDark
                ? scheme.surfaceContainerHigh.withValues(alpha: 0.78)
                : Colors.white.withValues(alpha: 0.88),
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(20),
              topRight: Radius.circular(20),
              bottomLeft: Radius.circular(5),
              bottomRight: Radius.circular(20),
            ),
            border: Border.all(
              color: scheme.outlineVariant.withValues(
                alpha: isDark ? 0.35 : 0.6,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (message.thinking?.trim().isNotEmpty ?? false) ...[
                AgentThoughtCollapsible(
                  thinking: message.thinking!,
                  modelUsed: message.modelUsed,
                  isStreaming: message.isStreamingThinking,
                ),
                if (message.text.isNotEmpty) const SizedBox(height: 8),
              ],
              if (message.text.isNotEmpty)
                SelectableText(
                  message.text,
                  style: TextStyle(
                    color: scheme.onSurface,
                    fontSize: 14.5,
                    height: 1.42,
                  ),
                ),
              const SizedBox(height: 6),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.auto_awesome_outlined,
                    size: 12,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '${message.timestamp.hour.toString().padLeft(2, '0')}:'
                    '${message.timestamp.minute.toString().padLeft(2, '0')}',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 10),
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      Clipboard.setData(ClipboardData(text: message.text));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Response copied to clipboard'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.copy_rounded,
                            size: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            'Copy',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _sendTypedMessage() {
    final text = _textController.text.trim();
    if (text.isEmpty) return;
    _handleUserTextInput(text);
    _textController.clear();
  }

  Widget _buildBottomInputArea(ThemeData theme) {
    final isActive = _isConnected || _isLocalSttActive;
    final scheme = theme.colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
      child: SafeArea(
        top: false,
        child: GlassContainer(
          blur: 22,
          opacity: 0.12,
          borderRadius: BorderRadius.circular(30),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              GlassActionButton(
                icon: _isCameraStreaming
                    ? (isCupertino
                        ? CupertinoIcons.videocam_fill
                        : Icons.videocam_rounded)
                    : (isCupertino
                        ? CupertinoIcons.videocam
                        : Icons.videocam_outlined),
                tooltip: _isCameraStreaming
                    ? 'Stop camera vision'
                    : 'Start camera vision',
                active: _isCameraStreaming,
                onPressed: _toggleCameraStreaming,
                size: 42,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: _textController,
                  style: TextStyle(color: scheme.onSurface, fontSize: 14.5),
                  minLines: 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _sendTypedMessage(),
                  decoration: InputDecoration(
                    filled: false,
                    hintText: 'Ask or command Zen...',
                    hintStyle: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 13.5,
                    ),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              GlassActionButton(
                icon: isCupertino
                    ? CupertinoIcons.arrow_up
                    : Icons.arrow_upward_rounded,
                tooltip: 'Send message',
                primary: true,
                onPressed: _sendTypedMessage,
                size: 42,
              ),
              const SizedBox(width: 6),
              GlassActionButton(
                icon: isActive
                    ? (isCupertino
                        ? CupertinoIcons.stop_fill
                        : Icons.stop_rounded)
                    : (isCupertino
                        ? CupertinoIcons.mic_fill
                        : Icons.mic_rounded),
                tooltip: isActive ? 'Stop listening' : 'Start listening',
                active: isActive,
                onPressed: _toggleConnection,
                size: 42,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Collapsible Material 3 / Cupertino tool-execution disclosure pill with
/// category iconography, expandable output inspection, and 1-tap Undo.
class _ToolDisclosureCard extends StatefulWidget {
  final String toolName;
  final String status;
  final String summary;
  final Map<String, dynamic> args;
  final Map<String, dynamic> result;
  final VoidCallback? onUndo;

  const _ToolDisclosureCard({
    super.key,
    required this.toolName,
    required this.status,
    required this.summary,
    required this.args,
    required this.result,
    this.onUndo,
  });

  @override
  State<_ToolDisclosureCard> createState() => _ToolDisclosureCardState();
}

class _ToolDisclosureCardState extends State<_ToolDisclosureCard> {
  bool _expanded = false;

  IconData _iconForTool(String name) {
    if (name.contains('admin') ||
        name.contains('lock') ||
        name.contains('unlock')) {
      return Icons.admin_panel_settings_outlined;
    }
    if (name.contains('som') || name.contains('shizuku')) {
      return Icons.ads_click_rounded;
    }
    if (name.contains('battery')) return Icons.battery_charging_full_rounded;
    if (name.contains('storage')) return Icons.storage_rounded;
    if (name.contains('volume') || name.contains('ringer')) {
      return Icons.volume_up_rounded;
    }
    if (name.contains('media')) return Icons.play_circle_outline_rounded;
    if (name.contains('brightness')) return Icons.brightness_6_rounded;
    if (name.contains('flashlight')) return Icons.flashlight_on_rounded;
    if (name.contains('alarm') || name.contains('timer')) {
      return Icons.alarm_rounded;
    }
    if (name.contains('calendar')) return Icons.event_rounded;
    if (name.contains('clipboard')) return Icons.content_paste_rounded;
    if (name.contains('url') || name.contains('web')) {
      return Icons.open_in_browser_rounded;
    }
    if (name.contains('memor') || name == 'remember' || name == 'recall') {
      return Icons.psychology_outlined;
    }
    if (name.contains('cua') ||
        name.contains('window') ||
        name.contains('screen')) {
      return Icons.desktop_windows_outlined;
    }
    if (name.contains('workflow') || name.contains('skill')) {
      return Icons.account_tree_outlined;
    }
    return Icons.bolt_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final isBlocked = widget.status == 'blocked';
    final isError = widget.status == 'error';

    final accent = isBlocked
        ? (isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706))
        : isError
            ? scheme.error
            : scheme.primary;

    final statusIcon = isBlocked
        ? Icons.block_rounded
        : isError
            ? Icons.error_outline_rounded
            : _iconForTool(widget.toolName);

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            HapticFeedback.selectionClick();
            setState(() => _expanded = !_expanded);
          },
          child: AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: isDark ? 0.10 : 0.08),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: accent.withValues(alpha: 0.32),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(statusIcon, size: 16, color: accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${widget.toolName} · ${widget.summary}',
                          maxLines: _expanded ? 4 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      if (widget.onUndo != null) ...[
                        const SizedBox(width: 6),
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                          ),
                          onPressed: widget.onUndo,
                          child: const Text(
                            'Undo',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                      Icon(
                        _expanded
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                  if (_expanded) ...[
                    const SizedBox(height: 8),
                    if (widget.args.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          'Args: ${jsonEncode(widget.args)}',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    SelectableText(
                      widget.result.isEmpty
                          ? widget.summary
                          : const JsonEncoder.withIndent('  ')
                              .convert(widget.result),
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
