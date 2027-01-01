import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/agent/agent_thought_bus.dart';
import '../../../core/agent/conversation_history.dart';
import '../../../core/agent/context_expander.dart';
import '../../../core/agent/dartantic_agent.dart';
import '../../../core/agent/workflow_pattern_miner.dart';
import '../../../core/agent/workspace_context.dart';
import '../../../core/audio/audio_playback_service.dart';
import '../../../core/audio/audio_recording_service.dart';
import '../../../core/database/local_database.dart';
import '../../../core/security/approval_center.dart';
import '../../../core/device_context/device_context_engine.dart';
import '../../../core/intent/intent_compiler.dart';
import '../../../core/memory/memory_extractor.dart';
import '../../../core/memory/memory_recall.dart';
import '../../../core/memory/memory_vector.dart';
import '../../../core/network/byok_provider_catalog.dart';
import '../../../core/network/cloud_inference_agent.dart';
import '../../../core/network/decision_engine.dart';
import '../../../core/network/llm_client.dart';
import '../../../core/network/local_bridge_daemon.dart';
import '../../../core/network/netmesh_kotlin_bridge.dart';
import '../../../core/network/netmesh_node.dart';
import '../../../core/network/network_adapter.dart';
import '../../../core/network/pc_bridge_client.dart';
import '../../../core/security/key_vault.dart';
import '../../../core/security/sensitive_app_guard.dart';
import '../../../core/sync/layers/clipboard_sync_layer.dart';
import '../../../core/sync/layers/file_sync_layer.dart';
import '../../../core/sync/layers/memory_sync_layer.dart';
import '../../../core/sync/layers/notification_sync_layer.dart';
import '../../../core/sync/sync_session.dart';
import '../../../platform/android/android_bridge.dart';
import '../../../platform/desktop/desktop_driver.dart';
import '../../tools/tool_definition.dart';
import '../../tools/tool_dispatcher.dart';
import '../../../core/video/camera_streaming_service.dart';
import '../../../core/voice/voice_session_controller.dart';
import '../../../core/workflow/workflow_scheduler_service.dart';
import '../../voice/voice_session_manager.dart';
import '../theme/zen_theme.dart';
import '../widgets/adaptive_components.dart';
import '../widgets/animated_glass_orb.dart';
import '../widgets/glass_container.dart';
import '../widgets/markdown_text.dart';
import 'chat_tab.dart';
import 'security_shield_tab.dart';
import 'settings_screen.dart';
import 'voice_screen.dart';

class HomeScreen extends StatefulWidget {
  final KeyVault keyVault;
  final LocalDatabase database;
  final SensitiveAppGuard guard;
  final ApprovalCenter approvalCenter;

  const HomeScreen({
    super.key,
    required this.keyVault,
    required this.database,
    required this.guard,
    required this.approvalCenter,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final AudioRecordingService _audioRecorder = AudioRecordingService();
  late final VoiceSessionManager _voice;
  AudioPlaybackService? _audioPlayback;

  LlmClient? _llmClient;
  CloudInferenceAgent? _dartanticAgent;
  late final DecisionEngine _decisionEngine;
  ToolDispatcher? _dispatcher;
  AndroidBridge? _androidBridge;
  DesktopDriver? _desktopDriver;
  PcBridgeClient? _pcBridgeClient;
  LocalBridgeDaemon? _localBridgeDaemon;
  NetMeshNode? _netMeshNode;
  SyncSession? _syncSession;

  bool _isThinking = false;
  Timer? _playbackEndTimer;
  String? _activePackage;
  bool _isAccessibilityEnabled = false;
  bool _isBatteryOptimizationIgnored = true;
  bool _isUsageAccessGranted = true;
  final List<ChatMessage> _chatMessages = [];

  StreamSubscription? _activePackageSub;
  StreamSubscription? _shieldAlertSub;
  StreamSubscription? _trayActionSub;

  Timer? _approvalPollTimer;
  StreamSubscription? _pcEventsSub;
  StreamSubscription? _pcRelaySub;
  StreamSubscription? _notifPostedSub;
  StreamSubscription? _approvalResolvedSub;
  bool _approvalNotifsPosted = false;

  late final CameraStreamingService _cameraStreaming;
  DeviceContextEngine? _deviceContextEngine;
  IntentCompiler? _intentCompiler;
  WorkflowSchedulerService? _workflowScheduler;
  bool _isCameraStreaming = false;
  StreamSubscription? _cameraStreamSub;

  final TextEditingController _textController = TextEditingController();
  final ScrollController _chatScrollController = ScrollController();
  int _lastChatCount = 0;
  int _chatUnseenCount = 0;

  StreamSubscription? _thoughtStreamSub;
  StreamSubscription? _spokenBeatSub;
  Timer? _thoughtClearTimer;
  Uint8List? _latestCameraFrame;

  bool _voiceThoughtsEnabled = true;
  String _activeThoughtRole = '';
  String _activeThoughtModel = '';
  String _activeThoughtPreview = '';

  late final MemoryRecallEngine _memoryRecall;
  WorkspaceContext? _workspaceContext;
  ContextExpander? _contextExpander;
  WorkflowPatternMiner? _workflowMiner;
  DateTime _lastWorkflowMineAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _workflowMineInterval = Duration(minutes: 10);
  int? _currentSessionId;

  @override
  void initState() {
    super.initState();
    _decisionEngine = DecisionEngine(keyVault: widget.keyVault);
    _memoryRecall = MemoryRecallEngine(widget.database);
    _workflowMiner = WorkflowPatternMiner(db: widget.database);
    _ensureSession();
    // Voice session owner — shared with VoiceScreen. The agent brain stays
    // here: finalized utterances are dispatched as queries, replies go back
    // through _speakResponse → _voice.speak.
    _voice = VoiceSessionManager(
      keyVault: widget.keyVault,
      recorder: _audioRecorder,
      playbackResolver: () => _audioPlayback,
      onUtterance: (text) {
        if (!mounted) return;
        _processAssistantQuery(text);
      },
      onError: (message) {
        if (!mounted) return;
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      },
      onSessionActiveChanged: (active) {
        final bridge = _androidBridge;
        if (Platform.isAndroid && bridge != null) {
          bridge.updateTrayStatus(isActive: active);
        }
        if (!active && mounted) {
          // Match the old disconnect behavior — don't leave a stale
          // "Thinking" shimmer after the session ends.
          setState(() => _isThinking = false);
        }
      },
    );
    _voice.addListener(_onVoiceChanged);
    widget.approvalCenter.addListener(_syncApprovalNotifications);
    WidgetsBinding.instance.addObserver(this);
    _cameraStreaming = CameraStreamingService(guard: widget.guard);
    _cameraStreamSub = _cameraStreaming.streamingStateStream.listen((active) {
      if (mounted) setState(() => _isCameraStreaming = active);
    });
    _thoughtStreamSub = AgentThoughtBus.instance.stream.listen(
      _onAgentThoughtEvent,
    );
    _spokenBeatSub = AgentThoughtBus.instance.spokenBeatStream.listen(
      _onSpokenThoughtBeat,
    );

    _initClients();
  }

  void _onVoiceChanged() {
    if (mounted) setState(() {});
  }

  // --- Voice state delegates (owned by VoiceSessionManager) ---
  bool get _isConnecting => _voice.toggling;
  bool get _isConnected => _voice.isActive;
  bool get _isLocalSttActive => _voice.isActive;
  bool get _isUserSpeaking => _voice.userSpeaking;
  String get _currentVoiceTranscript => _voice.liveTranscript;
  bool get _isCloudVoice => _voice.isCloud;

  /// Agent thinking OR voice-pipeline thinking (utterance dispatched,
  /// waiting for the first stream event).
  bool get _isAnyThinking => _isThinking || _voice.isThinking;

  void _onAgentThoughtEvent(AgentThoughtEvent event) {
    if (!mounted) return;
    _thoughtClearTimer?.cancel();

    final preview =
        event.spokenBeat ??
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
    if (!_voiceThoughtsEnabled || !_isLocalSttActive) {
      return;
    }
    if (_isSpeaking || _isUserSpeaking || event.agentId == 'live_voice') {
      return;
    }
    final beat = event.spokenBeat;
    if (beat == null || beat.trim().isEmpty) return;

    unawaited(_speakResponse(beat));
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
              ? 'Audible Agent Thoughts enabled'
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
    _syncApprovalNotifications();
  }

  /// Mirrors pending approvals into heads-up shade notifications while
  /// the app is backgrounded (Android). Foreground approvals are handled
  /// by the root ApprovalGateHost popup instead.
  Future<void> _syncApprovalNotifications() async {
    final bridge = _androidBridge;
    if (bridge == null) return;
    try {
      final state = WidgetsBinding.instance.lifecycleState;
      final backgrounded =
          state == AppLifecycleState.paused ||
          state == AppLifecycleState.inactive ||
          state == AppLifecycleState.hidden;
      final pending = widget.approvalCenter.pending;
      if (backgrounded && pending.isNotEmpty) {
        await bridge.showApprovalNotifications([
          for (final item in pending)
            {
              'id': ApprovalCenter.idOf(item),
              'tool': ApprovalCenter.toolNameOf(item),
              'args_preview': item['args']?.toString(),
              'sensitive': ApprovalCenter.requiresStepUp(item),
            },
        ]);
        _approvalNotifsPosted = true;
      } else if (_approvalNotifsPosted) {
        await bridge.dismissApprovalNotifications();
        _approvalNotifsPosted = false;
      }
    } catch (_) {}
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

    // Workspace context files (SOUL.md / USER.md / AGENTS.md / …) injected
    // into every system prompt — the OpenClaw/Hermes bootstrap-file layer.
    try {
      final supportDir = await getApplicationSupportDirectory();
      final workspaceDir = Directory('${supportDir.path}/assistant_workspace');
      _workspaceContext = WorkspaceContext(directory: workspaceDir);
      await _workspaceContext!.load();
      _contextExpander = ContextExpander(workspaceDir: workspaceDir);
    } catch (_) {
      _workspaceContext = null;
      _contextExpander = null;
    }

    final pcUrl = await widget.keyVault.getPcServerUrl();
    final relayUrl = await widget.keyVault.getPcRelayUrl();
    final signingSecret = await widget.keyVault
        .getOrCreatePcBridgeSigningSecret();
    final daemonPairingToken = await widget.keyVault
        .getOrCreateDaemonPairingToken();
    final pcAuthToken = await widget.keyVault.getPcBridgeAuthToken();
    _pcBridgeClient = PcBridgeClient(
      serverUrl: pcUrl,
      relayWebSocketUrl: relayUrl,
      signingSecret: signingSecret,
      authToken: pcAuthToken,
      serverCertFingerprint: await widget.keyVault.getPcServerCertFingerprint(),
      guard: widget.guard,
    );

    // Route approval decisions through the app-wide ApprovalCenter so
    // the root-mounted ApprovalGateHost can popup over any screen.
    // Sensitive tools additionally require biometric / device-credential
    // step-up (Android); other platforms fall back to the explicit tap.
    widget.approvalCenter
      ..resolver = ((id, approved) async =>
          await _pcBridgeClient?.resolveApproval(
            approvalId: id,
            approved: approved,
          ) ??
          false)
      ..stepUp = (reason) async {
        final bridge = _androidBridge;
        if (bridge == null) return true;
        try {
          final res = await bridge.verifyOwnerCredential(reason: reason);
          return res['verified'] == true;
        } catch (_) {
          return false;
        }
      };
    _startPcApprovalMonitoring();

    // Platform Driver setup
    if (Platform.isAndroid) {
      _androidBridge = AndroidBridge();
      _voice.bindAndroidBridge(_androidBridge!);
      _isAccessibilityEnabled = await _androidBridge!.isAccessibilityEnabled();
      _isBatteryOptimizationIgnored = await _androidBridge!
          .isBatteryOptimizationIgnored();
      _isUsageAccessGranted = await _androidBridge!.isUsageAccessGranted();
      await _androidBridge!.startForegroundService();
      if (await widget.keyVault.isFloatingButtonEnabled() &&
          await _androidBridge!.canDrawOverlays()) {
        await _androidBridge!.setFloatingButton(true);
      }
      await _androidBridge!.updateProtectedPackages(
        widget.guard.customProtectedPackages.toList(),
      );
      final dynamicSensitive = await _androidBridge!
          .scanDynamicSensitivePackages();
      if (dynamicSensitive.isNotEmpty) {
        widget.guard.registerHeuristicPackages(dynamicSensitive);
      }

      final notifGranted = await _androidBridge!
          .isNotificationPermissionGranted();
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

      // Background approval notifications: push bridge credentials so
      // shade actions can resolve approvals without the Flutter engine,
      // and mirror natively-resolved decisions back into the center.
      await _androidBridge!.configureApprovalBackend(
        serverUrl: pcUrl,
        authToken: pcAuthToken,
        signingSecret: signingSecret,
      );
      _approvalResolvedSub?.cancel();
      _approvalResolvedSub = _androidBridge!.approvalResolvedStream.listen((
        event,
      ) {
        final id = event['id']?.toString();
        if (id != null) widget.approvalCenter.remove(id);
      });
      // Catch up on any approvals that queued before the bridge existed.
      _syncApprovalNotifications();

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
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => _toggleConnection(),
            );
          }
        } else if (action == 'exit') {
          unawaited(_voice.stop());
          _audioRecorder.stopStreaming();
        }
      });

      // Microphone stays dormant on app launch. Voice only activates on explicit user touch (orb tap).
      // Voice streams (hotword, partials, TTS state, mic permission) are
      // owned by VoiceSessionManager via bindAndroidBridge above.

      // Initialize telephony service
      await _androidBridge!.initializeTelephony();

      // Phone Link style sync session to the configured PC host.
      unawaited(_initSyncSession(pcUrl));
    } else if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      _desktopDriver = DesktopDriver(
        onToggleVoice: _toggleConnection,
        onMessage: (message) {
          if (!mounted) return;
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(message)));
        },
      );
      await _desktopDriver!.initialize();

      // Desktop builds host the PC bridge in-process: no external server
      // required. The daemon exposes the same HTTP/SSE/UDP-discovery surface
      // that companion devices consume via PcBridgeClient.
      await _localBridgeDaemon?.stop();
      final daemon = LocalBridgeDaemon(
        database: widget.database,
        authToken: daemonPairingToken,
        guard: widget.guard,
        keyVault: widget.keyVault,
      );
      daemon.clipboardReader = () async =>
          (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      daemon.clipboardWriter = (text) =>
          Clipboard.setData(ClipboardData(text: text));
      daemon.screenFrameProvider = ({int? pid}) =>
          _desktopDriver!.captureScreen(pid: pid);
      daemon.desktopWindowsProvider = () => _desktopDriver!.listWindows();
      daemon.inputHandler = _handleRemotePcInput;
      _localBridgeDaemon = daemon;
      final daemonUrl = await daemon.start();
      if (daemonUrl != null) {
        _pcBridgeClient = PcBridgeClient(
          serverUrl: daemonUrl,
          relayWebSocketUrl: relayUrl,
          signingSecret: signingSecret,
          authToken: daemonPairingToken,
          serverCertFingerprint: _localBridgeDaemon!.tlsFingerprint,
          guard: widget.guard,
        );
      }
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
      llmClient: _llmClient,
      androidBridge: _androidBridge,
      pcBridgeClient: _pcBridgeClient,
      netMeshDelegate: _netMeshDelegate,
      desktopDriver: _desktopDriver,
      keyVault: widget.keyVault,
      activePackageName: _activePackage,
      deviceContextEngine: _deviceContextEngine,
      intentCompiler: _intentCompiler,
    );

    _localBridgeDaemon?.toolExecutor = (toolName, args) =>
        _dispatcher!.dispatch(toolName: toolName, args: args);

    // Desktop NetMesh node: serves inbound SKILL_REQUESTs through the
    // dispatcher and exposes outbound calls via NetMeshNetworkAdapter.
    // (Android uses the Kotlin SDK inside the foreground service.)
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      await _netMeshNode?.stop();
      _netMeshNode = NetMeshNode(
        keyVault: widget.keyVault,
        displayName: 'zenai',
        executor: (tool, args) =>
            _dispatcher!.dispatch(toolName: tool, args: args),
      );
      try {
        await _netMeshNode!.start();
      } catch (_) {
        // Mesh is best-effort: the bridge daemon remains the fallback.
      }
    }

    // NetMesh inbound skill requests (Kotlin SDK server in the
    // foreground service) route to the same dispatcher, so a paired
    // peer can drive this device's capabilities remotely.
    if (Platform.isAndroid) {
      NetMeshKotlinBridge.init();
      NetMeshKotlinBridge.skillHandler = (request) async {
        final paramsRaw = request['params'];
        Map<String, dynamic> params = <String, dynamic>{};
        if (paramsRaw is String && paramsRaw.isNotEmpty) {
          try {
            final decoded = jsonDecode(paramsRaw);
            if (decoded is Map) {
              params = Map<String, dynamic>.from(decoded);
            }
          } catch (_) {}
        }
        final dispatcher = _dispatcher;
        if (dispatcher == null) {
          return {'status': 'error', 'error': 'dispatcher not ready'};
        }
        return dispatcher.dispatch(
          toolName: request['skill']?.toString() ?? '',
          args: params,
        );
      };
    }

    await _configureAgent();

    final subAgentManager = SubAgentManager(
      db: widget.database,
      rootDispatcher: _dispatcher!,
      dartanticAgent: _dartanticAgent,
      llmClient: _llmClient,
    );
    _dispatcher!.setSubAgentManager(subAgentManager);

    _workflowScheduler?.dispose();
    _workflowScheduler = WorkflowSchedulerService(
      database: widget.database,
      dispatcher: _dispatcher!,
    );
    _workflowScheduler!.start();
  }

  /// Opens the Phone Link style sync session to the configured PC host.
  /// Runs on Android (the companion role); desktop builds act as the host
  /// via [LocalBridgeDaemon.syncHost]. Failures are non-fatal — the bridge
  /// client remains the fallback channel.
  Future<void> _initSyncSession(String pcUrl) async {
    try {
      final token = await widget.keyVault.getPcBridgeAuthToken();
      final fingerprint = await widget.keyVault.getPcServerCertFingerprint();
      final bridge = _androidBridge;
      final notifSource = bridge?.notificationPostedStream.map((raw) {
        final pkg = raw['packageName']?.toString() ?? '';
        final title = raw['title']?.toString() ?? '';
        final text = raw['text']?.toString() ?? '';
        final scrubbed = widget.guard.scrubNotification(
          packageName: pkg,
          title: title,
          text: text,
        );
        if (scrubbed == null) return <String, dynamic>{};
        return {
          'packageName': scrubbed['packageName'],
          'title': scrubbed['title'],
          'text': scrubbed['text'],
        };
      });
      final session = await SyncSession.connect(
        pcUrl,
        authToken: token,
        certFingerprint: fingerprint,
        clientName: 'android',
        layers: [
          MemorySyncClientLayer(
            database: widget.database,
            keyVault: widget.keyVault,
          ),
          NotificationSyncClientLayer(
            keyVault: widget.keyVault,
            archive: widget.database,
            notificationSource: notifSource,
          ),
          ClipboardSyncClientLayer(
            keyVault: widget.keyVault,
            readClipboard: () async =>
                (await Clipboard.getData(Clipboard.kTextPlain))?.text,
            writeClipboard: (text) =>
                Clipboard.setData(ClipboardData(text: text)),
          ),
          FileSyncClientLayer(keyVault: widget.keyVault),
        ],
      );
      await session.start();
      _syncSession = session;
    } catch (_) {
      _syncSession = null;
    }
  }

  /// Restarts the desktop NetMesh node (Settings "Restart" control).
  /// The Ed25519 seed is persisted, so the peer id survives the restart.
  Future<void> _restartNetMeshNode() async {
    await _netMeshNode?.stop();
    _netMeshNode = NetMeshNode(
      keyVault: widget.keyVault,
      displayName: 'zenai',
      executor: (tool, args) =>
          _dispatcher!.dispatch(toolName: tool, args: args),
    );
    try {
      await _netMeshNode!.start();
    } catch (_) {
      // Mesh is best-effort: the bridge daemon remains the fallback.
    }
  }

  /// NetMesh transport for `delegate_to_pc`: routes the tool call to the
  /// first known mesh peer over the encrypted session. Returns `null`
  /// when no peer is known or the call fails at the transport level, so
  /// `ToolDispatcher` falls back to the HTTP/WS bridge.
  Future<Map<String, dynamic>?> _netMeshDelegate(
    String tool,
    Map<String, dynamic> args,
  ) async {
    try {
      if (Platform.isAndroid) {
        if (!NetMeshKotlinBridge.isSupported) return null;
        final peers = await NetMeshKotlinBridge.peers();
        if (peers.isEmpty) return null;
        final peerId = peers.first['peerId']?.toString() ?? '';
        if (peerId.isEmpty) return null;
        return await NetMeshKotlinBridge.callSkill(peerId, tool, params: args);
      }
      final node = _netMeshNode;
      if (node == null || !node.isRunning) return null;
      final devices = await node.adapter.discoverDevices();
      if (devices.isEmpty) return null;
      final result = await node.adapter.executeRemote(
        devices.first.id,
        RemoteCommand(tool: tool, args: args),
      );
      return result.data;
    } catch (_) {
      return null;
    }
  }

  /// Handles remote input actions arriving over the local bridge daemon's
  /// `/ws/session` WebSocket channel (Link-to-Windows style control).
  Future<bool> _handleRemotePcInput(
    String action,
    Map<String, dynamic> args,
  ) async {
    final driver = _desktopDriver;
    if (driver == null) return false;
    double? d(String k) => (args[k] as num?)?.toDouble();
    int? i(String k) => (args[k] as num?)?.toInt();
    final pid = i('pid');
    final windowId = args['window_id'] ?? args['windowId'];
    final token = args['element_token'] as String?;
    final modifier = args['modifier'] as String?;
    try {
      switch (action) {
        case 'click':
        case 'left_click':
          return await driver.clickMouse(
            x: d('x'),
            y: d('y'),
            pid: pid,
            windowId: windowId,
            elementToken: token,
            modifier: modifier,
          );
        case 'right_click':
          return await driver.clickMouse(
            button: MouseButton.right,
            x: d('x'),
            y: d('y'),
            pid: pid,
            windowId: windowId,
            elementToken: token,
            modifier: modifier,
          );
        case 'double_click':
          return await driver.doubleClick(
            x: d('x'),
            y: d('y'),
            pid: pid,
            windowId: windowId,
            elementToken: token,
          );
        case 'move':
          final x = d('x');
          final y = d('y');
          if (x == null || y == null) return false;
          return await driver.moveMouse(x, y, pid: pid, windowId: windowId);
        case 'type':
          final text = args['text']?.toString() ?? '';
          if (text.isEmpty) return false;
          return await driver.typeText(
            text,
            elementToken: token,
            pid: pid,
            windowId: windowId,
          );
        case 'scroll':
          return await driver.scrollMouse(
            deltaX: i('delta_x') ?? i('dx') ?? 0,
            deltaY: i('delta_y') ?? i('dy') ?? 0,
            x: d('x'),
            y: d('y'),
            pid: pid,
            windowId: windowId,
          );
        case 'key':
          final key = args['key']?.toString() ?? '';
          if (key.isEmpty) return false;
          return await driver.pressKey(
            key,
            modifier: modifier,
            pid: pid,
            windowId: windowId,
          );
        case 'hotkey':
          final keys = args['keys']?.toString() ?? '';
          if (keys.isEmpty) return false;
          return await driver.hotkey(keys, pid: pid, windowId: windowId);
        case 'drag':
          final sx = d('start_x');
          final sy = d('start_y');
          final ex = d('end_x');
          final ey = d('end_y');
          if (sx == null || sy == null || ex == null || ey == null) {
            return false;
          }
          return await driver.dragMouse(
            startX: sx,
            startY: sy,
            endX: ex,
            endY: ey,
            pid: pid,
            windowId: windowId,
          );
        default:
          return false;
      }
    } catch (_) {
      return false;
    }
  }

  /// Resolves the active cloud provider (NVIDIA NIM by default) and rebuilds
  /// the [CloudInferenceAgent] bound to it.
  Future<void> _configureAgent() async {
    if (_dispatcher == null) return;
    _llmClient = await ByokProviderCatalog.resolveActiveClient(widget.keyVault);
    _dartanticAgent = CloudInferenceAgent(
      dispatcher: _dispatcher!,
      database: widget.database,
      llmClient: _llmClient,
      decisionEngine: _decisionEngine,
    );
    await _dartanticAgent!.initialize();
    _dispatcher!.setDartanticAgent(_dartanticAgent!);
  }

  /// True while any voice path is producing assistant speech.
  bool get _isSpeaking => _voice.isAssistantSpeaking;

  Color _statusColorFor(bool isDark) {
    if (_isConnecting) {
      return isDark ? const Color(0xFF60A5FA) : const Color(0xFF2563EB);
    }
    if (_isAnyThinking) {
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
    if (_isAnyThinking) return 'Thinking';
    if (_isSpeaking) return 'Speaking';
    if (_isUserSpeaking) return 'Listening';
    if (_isConnected) return 'Live';
    if (_isLocalSttActive) return 'Listening';
    return 'Ready';
  }

  String get _heroStatusText {
    if (_isConnecting) return 'Connecting...';
    if (_isAnyThinking) {
      return _pendingQueries.isNotEmpty
          ? 'Thinking... (+${_pendingQueries.length} queued)'
          : 'Thinking...';
    }
    if (_isSpeaking) return 'Speaking...';
    if (_isUserSpeaking) return 'Listening to you...';
    if (_isConnected) {
      return _isCloudVoice ? 'Live cloud session' : 'Live & listening';
    }
    if (_isLocalSttActive) {
      return _isCloudVoice ? 'Listening (cloud voice)' : 'Listening on device';
    }
    return 'Tap the orb to speak';
  }

  /// Speaks a reply through the best available voice path — delegated to
  /// [VoiceSessionManager] (cloud pipeline → standalone cloud TTS → device).
  Future<void> _speakResponse(String text) => _voice.speak(text);

  /// Orb tap: while the assistant is speaking, interrupt the reply
  /// (barge-in); otherwise toggle the voice session.
  void _toggleConnection() {
    final voice = _voice;
    if (voice.isCloud && voice.sessionState == VoiceSessionState.speaking) {
      unawaited(voice.interruptSpeaking());
      return;
    }
    unawaited(voice.toggle());
  }

  /// Opens the immersive full-page voice mode. Auto-starts a session when
  /// none is active so the screen opens ready to talk.
  void _openVoice() {
    if (!_voice.isActive && !_voice.toggling) {
      unawaited(_voice.toggle());
    }
    final isCupertino = ZenAdaptive.isCupertino(context);
    unawaited(
      Navigator.push(
        context,
        isCupertino
            ? CupertinoPageRoute<void>(
                builder: (_) => VoiceScreen(voice: _voice),
              )
            : MaterialPageRoute<void>(
                builder: (_) => VoiceScreen(voice: _voice),
              ),
      ),
    );
  }

  void _ensureSession() {
    _currentSessionId ??= widget.database.createConversationSession(
      title: 'Session ${DateTime.now().toIso8601String().substring(0, 16)}',
    );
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

  /// Serializes assistant queries: voice utterances, typed input, and
  /// starter prompts funnel through a FIFO queue so a barge-in or fast
  /// send can't launch concurrent agent runs that interleave chat bubbles.
  final List<String> _pendingQueries = [];
  bool _isDrainingQueries = false;

  Future<void> _processAssistantQuery(String userQuery) async {
    final clean = userQuery.trim();
    if (clean.isEmpty || _dispatcher == null) return;
    _pendingQueries.add(clean);
    if (_isDrainingQueries) return;
    _isDrainingQueries = true;
    try {
      while (_pendingQueries.isNotEmpty) {
        await _runAssistantQuery(_pendingQueries.removeAt(0));
      }
    } finally {
      _isDrainingQueries = false;
    }
  }

  Future<void> _runAssistantQuery(String userQuery) async {
    if (_dispatcher == null) return;

    final clean = userQuery.trim();
    if (clean.isEmpty) return;

    // Add user message to chat
    final userMsgId = DateTime.now().millisecondsSinceEpoch.toString();
    setState(() {
      _chatMessages.add(
        ChatMessage(
          id: userMsgId,
          isUser: true,
          text: clean,
          timestamp: DateTime.now(),
        ),
      );
    });

    _ensureSession();
    if (_currentSessionId != null) {
      widget.database.addConversationMessage(
        sessionId: _currentSessionId!,
        role: 'user',
        content: clean,
      );
    }

    // Replay recent persisted turns so follow-ups keep conversational
    // context. The just-saved user message is the current prompt and is
    // excluded; budgetConversationHistory bounds count and size.
    var priorMessages = const <AgentHistoryTurn>[];
    if (_currentSessionId != null) {
      final rows = widget.database.getRecentConversationMessages(
        _currentSessionId!,
        limit: 42,
      );
      final historyRows = rows.isNotEmpty && rows.last['role'] == 'user'
          ? rows.sublist(0, rows.length - 1)
          : rows;
      priorMessages = budgetConversationHistory(historyRows);
    }

    final isComputerUse = ToolDispatcher.isComputerUseRequest(clean);
    final isScreenVision = ToolDispatcher.isScreenVisionRequest(clean);

    // Re-resolve the active provider so a key configured in Settings is
    // picked up without an app restart.
    if (_llmClient == null) {
      await _configureAgent();
    }
    final hasAgent = _dartanticAgent?.isConfigured ?? false;

    setState(() {
      _isThinking = true;
    });

    try {
      final relevantMemories = _memoryRecall.hybridRecall(clean);
      final memoryContext = relevantMemories.isEmpty
          ? ''
          : '\n--- RECALLED MEMORIES ABOUT THE USER ---\n${relevantMemories.map((m) => '• ${m.content}').join('\n')}\n--- END RECALLED MEMORIES ---\n';

      // Refresh workspace context files each turn — they are small,
      // user-editable, and may change between messages.
      var workspaceContext = '';
      final wc = _workspaceContext;
      if (wc != null) {
        try {
          await wc.load();
          workspaceContext = wc.buildSystemContext();
        } catch (_) {}
      }

      // Expand `@file` / `@url` references (Hermes-style context refs)
      // into what the model sees; the stored/displayed message keeps
      // the original text.
      var agentPrompt = clean;
      final expander = _contextExpander;
      if (expander != null && clean.contains('@')) {
        try {
          final expansion = await expander.expand(clean);
          agentPrompt = expansion.text;
          for (final note in expansion.notes) {
            debugPrint('context-expander: $note');
          }
        } catch (_) {}
      }

      final String systemPrompt;
      if (isComputerUse) {
        systemPrompt =
            '''
You are Zen's Computer Use engine powered by cloud inference (NVIDIA NIM).
Personality: Calm, composed, precise, and efficient.
$memoryContext$workspaceContext
Your role is to execute GUI computer use actions, screen navigation, clicks, typing, gestures, and desktop OS commands using your declared function-calling tools (preferring element_token via cua_list_windows, cua_get_window_state, and cua_act on desktop).
''';
      } else {
        systemPrompt =
            '''
You are Zen, an intelligent, calm, mindful cross-platform companion powered by cloud inference (NVIDIA NIM).
Personality: Composed, concise, attentive, and helpful. You speak naturally with clarity and warmth.
$memoryContext$workspaceContext
You handle conversational intelligence, multi-step task planning, sub-agents, memory retention, workflows, device control, and knowledge queries.
Invoke your declared tools natively whenever device actions, memory operations, workflows, or CUA desktop automation are needed, and reply directly in natural language for conversational or knowledge questions.
''';
      }

      String response;
      var toolsAlreadyDispatched = false;

      if (hasAgent) {
        final toolDecls = ToolDefinitions.getAllDeclarations(
          isAndroid: Platform.isAndroid,
        );
        var isComplexTurn = CloudInferenceAgent.isComplexTask(
          taskDescription: agentPrompt,
        );
        if (!isComplexTurn) {
          final decided = await _decisionEngine.isComplexTask(
            prompt: agentPrompt,
          );
          if (decided == true) isComplexTurn = true;
        }
        final isSimpleTurn =
            !isComputerUse && !isScreenVision && !isComplexTurn;

        final streamingMsg = ChatMessage(
          id: 'stream_${DateTime.now().millisecondsSinceEpoch}',
          isUser: false,
          text: '',
          isStreamingThinking: true,
          timestamp: DateTime.now(),
        );
        // Insert the bubble immediately so the chat acknowledges the turn
        // during inference latency instead of sitting blank until the
        // first stream event arrives.
        var bubbleInserted = true;
        setState(() => _chatMessages.add(streamingMsg));
        var toolSeq = 0;
        InferenceResult? inferenceResult;

        void ensureStreamingBubble(String modelId) {
          streamingMsg.modelUsed ??= modelId;
        }

        await for (final ev in _dartanticAgent!.streamPrompt(
          prompt: agentPrompt,
          systemPrompt: systemPrompt,
          priorMessages: priorMessages,
          toolDeclarations: toolDecls,
          preferFastFlash: isSimpleTurn,
          thinkingLevel: isComputerUse
              ? 'medium'
              : (isSimpleTurn ? 'low' : 'high'),
          imageBytes: isScreenVision ? _latestCameraFrame : null,
          imageMimeType: 'image/jpeg',
          agentId: isComputerUse ? 'cua_agent' : 'zen_orchestrator',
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
              final idx = _chatMessages.indexOf(streamingMsg);
              if (idx >= 0) {
                _chatMessages.insert(idx, toolCard);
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

          if (ev.error != null && ev.error!.isNotEmpty && mounted) {
            ensureStreamingBubble(ev.modelUsed);
            setState(() {
              streamingMsg.isStreamingThinking = false;
              streamingMsg.text = 'Error: ${ev.error}';
            });
          }

          if (ev.finalResult != null) {
            inferenceResult = ev.finalResult;
          }
        }

        // Stream closed — stop the thinking shimmer even if no
        // finalResult event arrived.
        if (mounted) {
          setState(() => streamingMsg.isStreamingThinking = false);
        }

        if (inferenceResult != null) {
          toolsAlreadyDispatched =
              toolsAlreadyDispatched ||
              inferenceResult.executedTools.isNotEmpty;
          if (inferenceResult.output.trim().isNotEmpty) {
            response = inferenceResult.output;
          } else if (toolsAlreadyDispatched &&
              inferenceResult.executedTools.isNotEmpty) {
            final lastTool = inferenceResult.executedTools.last;
            final toolName = lastTool['tool'] ?? 'tool';
            final resultMap = lastTool['result'] as Map<String, dynamic>? ?? {};
            response = 'Executed $toolName: ${_toolStatus(resultMap)}';
          } else {
            response = '';
          }
          if (bubbleInserted && mounted) {
            setState(() {
              streamingMsg.isStreamingThinking = false;
              streamingMsg.modelUsed = inferenceResult!.modelUsed;
              if (inferenceResult.thinking.isNotEmpty) {
                streamingMsg.thinking = inferenceResult.thinking;
              }
              streamingMsg.text = response;
            });
          }
        } else {
          response = '';
        }

        if (bubbleInserted) {
          // Drop the placeholder bubble if the turn produced no content.
          if (streamingMsg.text.isEmpty &&
              (streamingMsg.thinking?.isEmpty ?? true) &&
              mounted) {
            setState(() => _chatMessages.remove(streamingMsg));
          }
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
                  final result = await _dispatcher!.dispatch(
                    toolName: tool,
                    args: args,
                  );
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

          unawaited(_speakResponse(response));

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
        response = 'Please configure a cloud provider API key in Settings → Configure models.';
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
              final result = await _dispatcher!.dispatch(
                toolName: tool,
                args: args,
              );
              setState(() {
                _chatMessages.add(
                  ChatMessage(
                    id: DateTime.now().millisecondsSinceEpoch.toString(),
                    isUser: false,
                    text: 'Executed $tool: ${result['status'] ?? 'done'}',
                    timestamp: DateTime.now(),
                  ),
                );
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
        _chatMessages.add(
          ChatMessage(
            id: DateTime.now().millisecondsSinceEpoch.toString(),
            isUser: false,
            text: response,
            timestamp: DateTime.now(),
          ),
        );
      });

      // If response was triggered from background (e.g. quick tile, accessibility button, or wake word),
      // speak the reply so the user hears it without looking at the screen.
      unawaited(_speakResponse(response));

      if (_currentSessionId != null) {
        widget.database.addConversationMessage(
          sessionId: _currentSessionId!,
          role: 'assistant',
          content: response,
        );
      }

      // Background auto-extraction of long-term user memories from this turn
      unawaited(_triggerBackgroundMemoryExtraction(clean, response));
      // Learn repeated tool sequences as reusable workflows (throttled).
      unawaited(_maybeMineWorkflows());
    } catch (e) {
      if (mounted) {
        setState(() {
          // Remove empty thinking placeholders left by interrupted turns.
          _chatMessages.removeWhere(
            (m) =>
                m.isStreamingThinking &&
                m.text.isEmpty &&
                (m.thinking?.isEmpty ?? true),
          );
          _chatMessages.add(
            ChatMessage(
              id: DateTime.now().millisecondsSinceEpoch.toString(),
              isUser: false,
              text: 'Error: $e',
              timestamp: DateTime.now(),
            ),
          );
        });
      }
    } finally {
      // Release the voice turn if the reply never reached speak() (error,
      // empty response, tool-call JSON) — otherwise the session parks in
      // `thinking` forever.
      _voice.markListening();
      if (mounted) {
        setState(() {
          _isThinking = false;
        });
      }
    }
  }

  Future<void> _triggerBackgroundMemoryExtraction(
    String userMessage,
    String assistantReply,
  ) async {
    try {
      final extractor = MemoryExtractor(
        dartanticAgent: _dartanticAgent,
        llmClient: _llmClient,
        decisionEngine: _decisionEngine,
      );

      final extracted = await extractor.extractMemories(
        userMessage: userMessage,
        assistantReply: assistantReply,
      );

      for (final memory in extracted) {
        final embedding = MemoryVectorEngine.serializeEmbedding(
          MemoryVectorEngine.generateEmbedding(memory.text),
        );
        widget.database.saveMemory(
          content: memory.text,
          category: memory.category,
          source: 'auto',
          origin: 'auto_extract',
          importance: memory.importance,
          embedding: embedding,
        );
      }
    } catch (_) {
      // Background extraction errors should not crash the foreground turn
    }
  }

  /// Throttled scan for repeated tool-call sequences worth auto-saving as
  /// workflows. Runs at most once every [_workflowMineInterval] after a
  /// completed turn; the miner itself is idempotent via
  /// `mined_workflow_patterns`.
  Future<void> _maybeMineWorkflows() async {
    final miner = _workflowMiner;
    if (miner == null || !widget.database.isInitialized) return;
    final now = DateTime.now();
    if (now.difference(_lastWorkflowMineAt) < _workflowMineInterval) return;
    _lastWorkflowMineAt = now;
    try {
      final saved = await miner.mine();
      if (!mounted) return;
      for (final wf in saved) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Auto-saved workflow "${wf.name}" — repeated ${wf.occurrences}×. '
              'Find it under Workflows or ask me to run it.',
            ),
            duration: const Duration(seconds: 6),
          ),
        );
      }
    } catch (_) {
      // Mining is best-effort; never surface errors to the chat turn.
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
        final data = event['data'];
        if (event['type'] == 'approval_request' &&
            data is Map<String, dynamic>) {
          widget.approvalCenter.upsert(data);
        } else if (event['type'] == 'approval_resolved' && data is Map) {
          final id = data['id']?.toString();
          if (id != null) widget.approvalCenter.remove(id);
        }
      });
    }
  }

  Future<void> _pollPcApprovals() async {
    if (_pcBridgeClient == null) return;
    try {
      final approvals = await _pcBridgeClient!.getPendingApprovals();
      widget.approvalCenter.replaceAll(approvals);
    } catch (e) {
      // Ignore polling errors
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
      _cameraStreaming.updateActivePackage(_activePackage);
      await _cameraStreaming.startStreaming(
        onFrame: (frame) => _latestCameraFrame = frame,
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
    widget.approvalCenter.removeListener(_syncApprovalNotifications);
    _activePackageSub?.cancel();
    _shieldAlertSub?.cancel();
    _trayActionSub?.cancel();
    _approvalPollTimer?.cancel();
    _pcEventsSub?.cancel();
    _pcRelaySub?.cancel();
    _notifPostedSub?.cancel();
    _approvalResolvedSub?.cancel();
    _playbackEndTimer?.cancel();
    _cameraStreamSub?.cancel();
    _cameraStreaming.dispose();
    _workflowScheduler?.dispose();
    _voice.dispose();
    _audioRecorder.dispose();
    _thoughtStreamSub?.cancel();
    _spokenBeatSub?.cancel();
    _thoughtClearTimer?.cancel();
    _chatScrollController.dispose();
    _audioPlayback?.dispose();
    _desktopDriver?.dispose();
    _localBridgeDaemon?.stop();
    _netMeshNode?.stop();
    _syncSession?.dispose();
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
        localBridgeDaemon: _localBridgeDaemon,
        netMeshNode: Platform.isAndroid ? null : _netMeshNode,
        onRestartNetMesh: Platform.isAndroid ? null : _restartNetMeshNode,
      ),
    ).then((_) async {
      // Voice provider settings may have changed — drop the cached TTS
      // client so the next reply/session picks up new keys and voices.
      _voice.invalidateTtsCache();
      await _initClients();
    });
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
                      style: Theme.of(ctx).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Enable Android services for hands-free controls and '
                      'the ZenAI accessibility button.',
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
                      subtitle: 'Exempt ZenAI from Doze battery optimization',
                      granted: _isBatteryOptimizationIgnored,
                      actionLabel: 'Allow',
                      onTap: () async {
                        await _androidBridge
                            ?.requestIgnoreBatteryOptimization();
                        final ok =
                            await _androidBridge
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
                      title: 'ZenAI Accessibility Button',
                      subtitle: _isAccessibilityEnabled
                          ? 'Enabled. Tap Android’s Accessibility button to '
                                'toggle voice listening.'
                          : 'Enable ZenAI in Android Accessibility settings to '
                                'add the voice button.',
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
            : FilledButton.tonal(onPressed: onTap, child: Text(actionLabel)),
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
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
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
                                'ZenAI',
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
                                  setState(() {
                                    _chatMessages.clear();
                                    _chatUnseenCount = 0;
                                  });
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
                                    ? CupertinoIcons.waveform
                                    : Icons.graphic_eq_rounded,
                                size: 20,
                                color: _isConnected || _isLocalSttActive
                                    ? scheme.primary
                                    : scheme.onSurfaceVariant,
                              ),
                              tooltip: 'Voice mode',
                              visualDensity: VisualDensity.compact,
                              onPressed: _openVoice,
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

                // Single-Page Assistant Workspace
                Expanded(child: _buildAssistantView(theme)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAssistantView(ThemeData theme) {
    final hasMessages = _chatMessages.isNotEmpty;
    final scheme = theme.colorScheme;
    final missingPerms = _missingAndroidPermissionsCount;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: Column(
          children: [
            if (missingPerms > 0) _buildPermissionsPill(theme, missingPerms),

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
                    isThinking: _isAnyThinking,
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

            // Jump-to-latest pill when reading history during new turns.
            if (_chatUnseenCount > 0 && hasMessages)
              _buildJumpToLatestPill(theme),

            // Bottom Composer Pill
            _buildBottomInputArea(theme),
          ],
        ),
      ),
    );
  }

  Widget _buildPermissionsPill(ThemeData theme, int count) {
    final isDark = ZenAdaptive.isDark(context);
    final warnColor = isDark
        ? const Color(0xFFFBBF24)
        : const Color(0xFFD97706);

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
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 44,
              height: 4,
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: 0.48),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            const SizedBox(height: 18),
            Text(
              'What can I help you with?',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.35,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Ask a question, control your device, or try a suggestion.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: scheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                for (final item in starters)
                  SizedBox(
                    width: 164,
                    child: Material(
                      color: scheme.surfaceContainerLow.withValues(alpha: 0.9),
                      borderRadius: BorderRadius.circular(18),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(18),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          _handleUserTextInput(item.prompt);
                        },
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 66),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(
                              color: scheme.outlineVariant.withValues(
                                alpha: 0.55,
                              ),
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 36,
                                height: 36,
                                decoration: BoxDecoration(
                                  color: scheme.primaryContainer.withValues(
                                    alpha: 0.7,
                                  ),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Icon(
                                  item.icon,
                                  size: 19,
                                  color: scheme.primary,
                                ),
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Text(
                                  item.label,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.onSurface,
                                    height: 1.2,
                                  ),
                                ),
                              ),
                              Icon(
                                isCupertino
                                    ? CupertinoIcons.arrow_up_right
                                    : Icons.arrow_outward_rounded,
                                size: 15,
                                color: scheme.onSurfaceVariant,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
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
              onTap: _voice.clearLiveTranscript,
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

  Widget _buildJumpToLatestPill(ThemeData theme) {
    final scheme = theme.colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.only(right: 14, bottom: 4),
        child: ActionChip(
          avatar: Icon(
            isCupertino
                ? CupertinoIcons.arrow_down
                : Icons.arrow_downward_rounded,
            size: 16,
            color: scheme.primary,
          ),
          label: Text(
            _chatUnseenCount == 1
                ? 'New message'
                : '$_chatUnseenCount new messages',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: scheme.primary,
            ),
          ),
          backgroundColor: scheme.surfaceContainerHighest.withValues(
            alpha: 0.85,
          ),
          side: BorderSide(color: scheme.primary.withValues(alpha: 0.4)),
          onPressed: () {
            HapticFeedback.selectionClick();
            if (_chatScrollController.hasClients) {
              _chatScrollController.animateTo(
                0,
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeOut,
              );
            }
            setState(() => _chatUnseenCount = 0);
          },
        ),
      ),
    );
  }

  Widget _buildConversationList() {
    // Track growth for the jump-to-latest pill; the reversed list already
    // anchors at the newest message when the user is at the bottom.
    if (_chatMessages.length != _lastChatCount) {
      final delta = _chatMessages.length - _lastChatCount;
      _lastChatCount = _chatMessages.length;
      if (delta > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_chatScrollController.hasClients) return;
          final nearBottom = _chatScrollController.position.pixels < 120;
          if (nearBottom) {
            _chatScrollController.jumpTo(0);
            if (_chatUnseenCount != 0 && mounted) {
              setState(() => _chatUnseenCount = 0);
            }
          } else if (mounted) {
            setState(() => _chatUnseenCount += delta);
          }
        });
      }
    }

    // Retry affordance only on the newest assistant reply.
    String? lastAssistantId;
    for (final m in _chatMessages.reversed) {
      if (!m.isUser && m.toolData == null) {
        lastAssistantId = m.id;
        break;
      }
    }

    return ListView.builder(
      controller: _chatScrollController,
      reverse: true,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      itemCount: _chatMessages.length,
      itemBuilder: (context, index) {
        final message = _chatMessages[_chatMessages.length - 1 - index];
        return _buildMessageBubble(
          message,
          // Hidden while a turn is in-flight — regenerating mid-stream
          // would race the live streaming placeholder.
          showRetry:
              !message.isUser &&
              message.id == lastAssistantId &&
              !_isDrainingQueries,
        );
      },
    );
  }

  String _summarizeToolResult(Map<String, dynamic> result) {
    if (result.isEmpty) return 'Completed.';
    if (result.containsKey('error')) return '${result['error']}';
    if (result['status'] == 'blocked' || result.containsKey('blocked')) {
      final alert =
          result['security_alert'] ??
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
      return memories
          .take(6)
          .map((m) {
            final map = m is Map ? m : {'key': 'item', 'value': m.toString()};
            return '${map['key'] ?? map['category'] ?? 'memory'}: '
                '${map['value'] ?? map['content'] ?? m}';
          })
          .join('\n');
    }

    final plans = filtered['plans'];
    if (plans is List) {
      if (plans.isEmpty) return 'No task plans yet.';
      return plans
          .take(6)
          .map((p) {
            final map = p is Map ? p : {'goal': p.toString()};
            return '${map['goal'] ?? map['id'] ?? 'Plan'} '
                '(${map['status'] ?? 'planned'})';
          })
          .join('\n');
    }

    final workflows = filtered['workflows'];
    if (workflows is List) {
      if (workflows.isEmpty) return 'No saved workflows.';
      return workflows
          .take(6)
          .map((w) {
            final map = w is Map ? w : {'name': w.toString()};
            return '${map['name'] ?? map['id'] ?? 'workflow'}';
          })
          .join('\n');
    }

    final scheduled = filtered['scheduled_workflows'];
    if (scheduled is List) {
      if (scheduled.isEmpty) return 'No scheduled routines.';
      return scheduled
          .take(6)
          .map((s) {
            final map = s is Map ? s : {'name': s.toString()};
            return '${map['workflow_name'] ?? map['name'] ?? 'routine'}';
          })
          .join('\n');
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

  /// Re-runs the most recent user query, dropping the assistant replies
  /// that followed it (true regenerate semantics).
  void _regenerateLastResponse() {
    final idx = _chatMessages.lastIndexWhere((m) => m.isUser);
    if (idx < 0) return;
    final query = _chatMessages[idx].text;
    HapticFeedback.selectionClick();
    setState(() {
      _chatMessages.removeRange(idx + 1, _chatMessages.length);
      _chatUnseenCount = 0;
    });
    _processAssistantQuery(query);
  }

  Widget _buildMessageBubble(ChatMessage message, {bool showRetry = false}) {
    if (message.toolData != null) {
      final data = message.toolData!;
      final tool = data['tool']?.toString() ?? 'tool';
      final status = data['status']?.toString() ?? 'done';
      final args = (data['args'] as Map?)?.cast<String, dynamic>() ?? {};
      final result = (data['result'] as Map?)?.cast<String, dynamic>() ?? {};
      final canUndo =
          !status.contains('error') &&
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
                // Raw text while streaming — partial markdown (unclosed
                // fences/bold) would render wrong mid-flight.
                message.isStreamingThinking
                    ? SelectableText(
                        message.text,
                        style: TextStyle(
                          color: scheme.onSurface,
                          fontSize: 14.5,
                          height: 1.42,
                        ),
                      )
                    : MarkdownText(
                        data: message.text,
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
                  _buildBubbleAction(
                    icon: Icons.copy_rounded,
                    label: 'Copy',
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: message.text));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Response copied to clipboard'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                  ),
                  if (message.text.isNotEmpty) ...[
                    const SizedBox(width: 10),
                    _buildBubbleAction(
                      icon: Icons.volume_up_outlined,
                      label: 'Speak',
                      onTap: () {
                        HapticFeedback.selectionClick();
                        unawaited(_speakResponse(message.text));
                      },
                    ),
                  ],
                  if (showRetry) ...[
                    const SizedBox(width: 10),
                    _buildBubbleAction(
                      icon: Icons.refresh_rounded,
                      label: 'Retry',
                      onTap: _regenerateLastResponse,
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBubbleAction({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: scheme.onSurfaceVariant),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(fontSize: 10.5, color: scheme.onSurfaceVariant),
            ),
          ],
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
                border: Border.all(color: accent.withValues(alpha: 0.32)),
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
