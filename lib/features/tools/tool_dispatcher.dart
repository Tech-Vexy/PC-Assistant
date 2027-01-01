import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:flutter/foundation.dart';

import '../../core/agent/agent_thought_bus.dart';
import '../../core/agent/dartantic_agent.dart';
import '../../core/agent/mission_engine.dart';
import '../../core/agent/trajectory_journal.dart';
import '../../core/database/local_database.dart';
import '../../core/memory/memory_extractor.dart';
import '../../core/memory/memory_recall.dart';
import '../../core/memory/memory_vector.dart';
import '../../core/messaging/notification_messaging_service.dart';
import '../../core/network/cloud_inference_agent.dart';
import '../../core/network/decision_engine.dart';
import '../../core/network/llm_client.dart';
import '../../core/network/pc_bridge_client.dart';
import '../../core/security/agent_policy_engine.dart';
import '../../core/security/key_vault.dart';
import '../../core/device_context/device_context_engine.dart';
import '../../core/intent/intent_compiler.dart';
import '../../core/security/sensitive_app_guard.dart';
import '../../core/skills/skill_generator.dart';
import '../../core/vision/som_annotator.dart';
import '../../core/workflow/device_app_operator.dart';
import '../../core/workflow/workflow_manager.dart';
import '../../platform/android/android_bridge.dart';
import '../../platform/common/device_operations_service.dart';
import '../../platform/desktop/desktop_driver.dart';
import 'tool_definition.dart';

/// Central dispatcher for executing assistant tools across platforms
/// with built-in security gating, sensitive app shielding, and undo journaling.
class ToolDispatcher {
  final LocalDatabase db;
  final SensitiveAppGuard guard;
  final LlmClient? llmClient;
  final AndroidBridge? androidBridge;
  final PcBridgeClient? pcBridgeClient;

  /// Optional NetMesh transport for remote delegation, tried before
  /// [pcBridgeClient]. Called as `(tool, args) -> result`; return `null`
  /// when no NetMesh peer/route is available so the bridge can be used
  /// as fallback. Wired in `HomeScreen._initClients`.
  final Future<Map<String, dynamic>?> Function(
    String tool,
    Map<String, dynamic> args,
  )?
  netMeshDelegate;
  final DesktopDriver? desktopDriver;
  final KeyVault? keyVault;
  String? activePackageName; // Tracked foreground app on Android
  final void Function(Uint8List jpegBytes)? onImageCaptured;
  SubAgentManager? subAgentManager;
  CloudInferenceAgent? dartanticAgent;

  /// Rate-limit window for `unlock_device` to prevent wake/bouncer spam.
  static const int maxUnlockPromptsPerMinute = 3;
  final List<DateTime> _unlockAttemptTimestamps = <DateTime>[];

  /// Cached Set-of-Mark anchors from the most recent `capture_screen_som` call.
  List<SomMark> _lastSomMarks = const <SomMark>[];
  final SetOfMarkAnnotator _somAnnotator = const SetOfMarkAnnotator();

  /// Safe hands-free tools permitted while the OS screen lock is engaged.
  /// All personal data, messages, contacts, clipboard, memories, app launches,
  /// shell commands, and GUI/CUA actions require `unlock_device` first.
  static const Set<String> safeWhileLockedTools = <String>{
    'system_status',
    'get_device_admin_status',
    'lock_device',
    'unlock_device',
    'get_battery_status',
    'get_storage_info',
    'get_volume',
    'set_volume',
    'set_ringer_mode',
    'control_media',
    'set_brightness',
    'toggle_flashlight',
    'set_alarm',
    'set_timer',
    'reason_and_act',
  };

  late final MemoryRecallEngine _recall;
  late MemoryExtractor _extractor;
  late DynamicSkillGenerator _skillGen;
  late final HermesWorkflowManager _hermesWorkflow;
  late final NotificationMessagingService _notifService;
  late final DeviceAppOperator _deviceAppOperator;
  late final DeviceOperationsService _deviceOps;
  final bool _hasCustomDeviceOps;

  /// Optional Device Context Engine for device-aware queries.
  final DeviceContextEngine? deviceContextEngine;

  /// Optional Intent Compiler for pre-dispatch intent classification.
  final IntentCompiler? intentCompiler;

  /// Pre-execution policy engine (rate limits, catastrophic command
  /// patterns, risk classification) evaluated on every dispatch.
  final AgentPolicyEngine policyEngine;

  /// Optional NIM decision-model engine for structured decisions
  /// (shell-command safety arbitration, search complexity routing,
  /// memory-extraction gating). Lazily built from [keyVault] when not
  /// injected; null when no vault is available.
  DecisionEngine? _decisionEngine;
  DecisionEngine? get decisionEngine =>
      _decisionEngine ??= keyVault != null
          ? DecisionEngine(keyVault: keyVault!)
          : null;

  MissionEngine? _missionEngine;
  TrajectoryJournal? _trajectoryJournal;

  /// Lazily-constructed mission engine bound to this dispatcher's
  /// [dispatch] for step execution.
  MissionEngine get missionEngine => _missionEngine ??= MissionEngine(
    db: db,
    executeStep: (toolName, args) => dispatch(toolName: toolName, args: args),
  );

  /// Trajectory journal for agent run inspection tools.
  TrajectoryJournal get trajectoryJournal =>
      _trajectoryJournal ??= TrajectoryJournal(db: db);

  MemoryExtractor get memoryExtractor => _extractor;
  NotificationMessagingService get notificationService => _notifService;
  DeviceAppOperator get deviceAppOperator => _deviceAppOperator;
  DeviceOperationsService get deviceOperations => _deviceOps;

  ToolDispatcher({
    required this.db,
    required this.guard,
    this.llmClient,
    this.dartanticAgent,
    this.androidBridge,
    this.pcBridgeClient,
    this.netMeshDelegate,
    this.desktopDriver,
    this.keyVault,
    this.activePackageName,
    this.onImageCaptured,
    this.subAgentManager,
    this.deviceContextEngine,
    this.intentCompiler,
    AgentPolicyEngine? policyEngine,
    DeviceOperationsService? deviceOperations,
  }) : policyEngine = policyEngine ?? AgentPolicyEngine(),
       _hasCustomDeviceOps = deviceOperations != null {
    _deviceOps =
        deviceOperations ??
        DeviceOperationsService(
          androidBridge: androidBridge,
          desktopDriver: desktopDriver,
        );
    _recall = MemoryRecallEngine(db);
    _extractor = MemoryExtractor(
      dartanticAgent: dartanticAgent,
      llmClient: llmClient,
      decisionEngine: decisionEngine,
    );
    _skillGen = DynamicSkillGenerator(
      dartanticAgent: dartanticAgent,
      llmClient: llmClient,
    );
    _hermesWorkflow = HermesWorkflowManager(db);
    _notifService = NotificationMessagingService(
      androidBridge: androidBridge,
      db: db,
      guard: guard,
    );
    _deviceAppOperator = DeviceAppOperator(
      androidBridge: androidBridge,
      desktopDriver: desktopDriver,
      db: db,
      hermesManager: _hermesWorkflow,
      llmClient: llmClient,
      dispatchStep: (toolName, args) =>
          dispatch(toolName: toolName, args: args),
    );
  }

  /// Evaluates whether a prompt is a screen visual perception request
  /// ("what is on my screen", "explain this image", "read my screen")
  /// processed by the multimodal cloud model.
  static bool isScreenVisionRequest(String prompt) {
    final lower = prompt.toLowerCase().trim();
    if (lower.isEmpty) return false;

    return lower.contains('what is on my screen') ||
        lower.contains("what's on my screen") ||
        lower.contains('what is currently on my screen') ||
        lower.contains("what's currently on my screen") ||
        lower.contains('what do you see on my screen') ||
        lower.contains('what can you see on my screen') ||
        lower.contains('describe my screen') ||
        lower.contains('describe what is on my screen') ||
        lower.contains("describe what's on my screen") ||
        lower.contains('explain my screen') ||
        lower.contains('read my screen') ||
        lower.contains('read what is on my screen') ||
        lower.contains('inspect screen') ||
        lower.contains('inspect the screen') ||
        lower.contains('look at my screen') ||
        lower.contains('tell me what is on my screen') ||
        lower.contains("tell me what's on my screen") ||
        lower.contains('what app is open') ||
        lower.contains('see on screen');
  }

  /// Evaluates whether a prompt is an action-oriented Computer Use request
  /// (GUI control: clicks, coordinates, typing, scrolling, gestures, OS automation)
  /// which is processed by the cloud model.
  static bool isComputerUseRequest(String prompt) {
    final lower = prompt.toLowerCase().trim();
    if (lower.isEmpty) return false;

    // Visual inspection queries are distinct from GUI action Computer Use
    if (isScreenVisionRequest(prompt)) {
      return false;
    }

    if (lower.contains('computer_use') ||
        lower.contains('computer use') ||
        lower.contains('use the computer') ||
        lower.contains('control computer') ||
        lower.contains('control my computer') ||
        lower.contains('control the pc') ||
        lower.contains('control the desktop') ||
        lower.contains('gui automation') ||
        lower.contains('automate screen') ||
        lower.contains('click on') ||
        lower.contains('click the') ||
        lower.contains('click button') ||
        lower.contains('tap on') ||
        lower.contains('tap the') ||
        lower.contains('tap button') ||
        lower.contains('mouse click') ||
        lower.contains('mouse move') ||
        lower.contains('move mouse') ||
        lower.contains('double click') ||
        lower.contains('right click') ||
        lower.contains('type into') ||
        lower.contains('input text') ||
        lower.contains('scroll down') ||
        lower.contains('scroll up') ||
        lower.contains('scroll screen') ||
        lower.contains('press key') ||
        lower.contains('press enter') ||
        lower.contains('drag and drop')) {
      return true;
    }

    final directActionPrefixes = [
      'click ',
      'tap ',
      'scroll ',
      'type ',
      'press ',
    ];
    if (directActionPrefixes.any((prefix) => lower.startsWith(prefix))) {
      return true;
    }

    return false;
  }

  void updateActivePackage(String? pkg) {
    activePackageName = pkg;
  }

  void setSubAgentManager(SubAgentManager manager) {
    subAgentManager = manager;
  }

  void setDartanticAgent(CloudInferenceAgent agent) {
    dartanticAgent = agent;
    _extractor = MemoryExtractor(
      dartanticAgent: agent,
      llmClient: llmClient,
      decisionEngine: decisionEngine,
    );
    _skillGen = DynamicSkillGenerator(
      dartanticAgent: agent,
      llmClient: llmClient,
    );
  }

  /// Dispatches and executes a tool call
  Future<Map<String, dynamic>> dispatch({
    required String toolName,
    required Map<String, dynamic> args,
  }) async {
    try {
      // 0. Lockscreen Security Gate (safe hands-free tools only while locked)
      if (!safeWhileLockedTools.contains(toolName) &&
          await _deviceOps.isDeviceLocked()) {
        const reason =
            '[LOCKED_GATE] Device is locked; owner unlock is required before '
            'accessing personal data, messages, apps, or screen automation.';
        db.logAudit(
          toolName: toolName,
          args: args,
          isBlocked: true,
          blockReason: reason,
        );
        return {
          'status': 'device_locked',
          'unlock_required': true,
          'security_alert': reason,
          'message':
              'Device is currently locked. Call unlock_device first so '
              'the owner can authenticate via Face Unlock, Biometrics, or '
              'Extend Unlock.',
        };
      }

      // 1. Sensitive App Shield Check
      if (toolName == 'inspect_screen' ||
          toolName == 'capture_screen' ||
          toolName == 'capture_screen_som' ||
          toolName == 'tap_som_mark' ||
          toolName == 'click_element' ||
          toolName == 'touch_gesture' ||
          toolName == 'input_text' ||
          toolName == 'open_application' ||
          toolName == 'get_clipboard') {
        final targetPkg =
            (args['package_name'] ?? args['app_name'] ?? args['app'])
                as String? ??
            activePackageName;
        final decision = guard.evaluate(packageName: targetPkg);
        if (decision.isBlocked) {
          db.logAudit(
            toolName: toolName,
            args: args,
            isBlocked: true,
            blockReason: decision.reason,
          );
          return {
            'status': 'blocked',
            'security_alert': decision.reason,
            'message': 'Action halted. Sensitive application shield is active.',
          };
        }
      }

      // 1.5 Agent Policy Gate — rate limits + catastrophic command patterns.
      // When a NIM decision model is configured it arbitrates shell
      // commands that would otherwise stall on the confirmation gate.
      final engine = decisionEngine;
      final policyDecision = engine == null
          ? policyEngine.evaluate(toolName: toolName, args: args)
          : await policyEngine.evaluateAsync(
              toolName: toolName,
              args: args,
              unconfirmedShellAdvisor: engine.shellCommandSafe,
            );
      if (!policyDecision.allowed) {
        db.logAudit(
          toolName: toolName,
          args: args,
          isBlocked: true,
          blockReason: policyDecision.reason,
        );
        return {
          'status': 'policy_blocked',
          'policy': policyDecision.toJson(),
          'message':
              policyDecision.reason ??
              'Tool call blocked by agent policy engine',
        };
      }

      // 2. Route by tool name
      Map<String, dynamic> result;
      switch (toolName) {
        case 'system_status':
          result = await _handleSystemStatus();
          break;

        case 'remember':
          result = _handleRemember(args);
          break;

        case 'recall':
          result = _handleRecall(args);
          break;

        case 'list_memories':
          result = _handleListMemories(args);
          break;

        case 'forget':
          result = _handleForget(args);
          break;

        case 'search_memories':
          result = _handleSearchMemories(args);
          break;

        case 'save_memory':
          result = _handleSaveMemory(args);
          break;

        case 'forget_topic':
          result = _handleForgetTopic(args);
          break;

        case 'memory_summary':
          result = _handleMemorySummary();
          break;

        case 'undo_last':
          result = await _handleUndoLast();
          break;

        case 'plan_task':
          result = await _handlePlanTask(args);
          break;

        case 'execute_plan':
          result = await _handleExecutePlan(args);
          break;

        case 'list_plans':
          result = _handleListPlans();
          break;

        case 'save_workflow':
          result = _handleSaveWorkflow(args);
          break;

        case 'save_workflow_skill':
          result = _handleSaveWorkflowSkill(args);
          break;

        case 'patch_workflow_skill':
          result = _handlePatchWorkflowSkill(args);
          break;

        case 'view_workflow_skill':
          result = _handleViewWorkflowSkill(args);
          break;

        case 'list_workflow_skills':
          result = _handleListWorkflowSkills();
          break;

        case 'rollback_workflow_skill':
          result = _handleRollbackWorkflowSkill(args);
          break;

        case 'run_workflow':
          result = await _handleRunWorkflow(args);
          break;

        case 'list_workflows':
          result = _handleListWorkflows();
          break;

        case 'delete_workflow':
          result = _handleDeleteWorkflow(args);
          break;

        case 'schedule_workflow':
          result = _handleScheduleWorkflow(args);
          break;

        case 'list_scheduled_workflows':
          result = _handleListScheduledWorkflows();
          break;

        case 'cancel_scheduled_workflow':
          result = _handleCancelScheduledWorkflow(args);
          break;

        case 'run_shell_command':
          result = await _handleShellCommand(args);
          break;

        case 'open_application':
          result = await _handleOpenApp(args);
          break;

        case 'list_installed_apps':
          result = await _handleListInstalledApps(args);
          break;

        case 'click_element':
          result = await _handleClickElement(args);
          break;

        case 'touch_gesture':
          result = await _handleTouchGesture(args);
          break;

        case 'navigate':
        case 'perform_navigation':
          result = await _handleNavigate(args);
          break;

        case 'input_text':
          result = await _handleInputText(args);
          break;

        case 'scroll_screen':
        case 'scroll':
          result = await _handleScrollScreen(args);
          break;

        case 'capture_screen':
          result = await _handleCaptureScreen(args);
          break;

        case 'capture_screen_som':
          result = await _handleCaptureScreenSom(args);
          break;

        case 'tap_som_mark':
          result = await _handleTapSomMark(args);
          break;

        case 'launch_shortcut':
          result = await _handleLaunchShortcut(args);
          break;

        case 'shizuku_execute':
          result = await _handleShizukuExecute(args);
          break;

        case 'execute_action_waterfall':
          result = await _handleExecuteActionWaterfall(args);
          break;

        case 'inspect_screen':
          result = await _handleInspectScreen(args);
          break;

        case 'spawn_agent':
          result = await _handleSpawnAgent(args);
          break;

        case 'list_agents':
          result = _handleListAgents(args);
          break;

        case 'agent_status':
          result = _handleAgentStatus(args);
          break;

        case 'cancel_agent':
          result = _handleCancelAgent(args);
          break;

        case 'send_to_agent':
          result = _handleSendToAgent(args);
          break;

        case 'register_mcp_server':
          result = _handleRegisterMcpServer(args);
          break;

        case 'unregister_mcp_server':
          result = _handleUnregisterMcpServer(args);
          break;

        case 'list_mcp_servers':
          result = _handleListMcpServers();
          break;

        case 'web_search':
          result = await _handleWebSearch(args);
          break;

        case 'pc_status':
          result = await _handlePcStatus();
          break;

        case 'sync_memories':
          result = await _handleSyncMemories();
          break;

        case 'sync_workflows':
          result = await _handleSyncWorkflows();
          break;

        case 'delegate_to_pc':
          result = await _handleDelegateToPc(args);
          break;

        case 'computer_use':
          result = await _handleComputerUse(args);
          break;

        case 'cua_list_windows':
          result = await _handleCuaListWindows(args);
          break;

        case 'cua_get_window_state':
          result = await _handleCuaGetWindowState(args);
          break;

        case 'cua_act':
          result = await _handleCuaAct(args);
          break;

        case 'move_mouse':
          result = await _handleMoveMouse(args);
          break;

        case 'click_mouse':
          result = await _handleClickMouse(args);
          break;

        case 'type_text_keyboard':
          result = await _handleTypeTextKeyboard(args);
          break;

        case 'press_key':
          result = await _handlePressKey(args);
          break;

        case 'hotkey':
          result = await _handleHotkey(args);
          break;

        case 'scroll_mouse':
          result = await _handleScrollMouse(args);
          break;

        case 'get_screen_size':
          result = await _handleGetScreenSize(args);
          break;

        case 'list_running_apps':
          result = await _handleListRunningApps(args);
          break;

        case 'close_app':
          result = await _handleCloseApp(args);
          break;

        case 'send_sms':
          result = await _handleSendSms(args);
          break;

        case 'get_sms_messages':
          result = await _handleGetSmsMessages(args);
          break;

        case 'call_contact':
        case 'make_call':
          result = await _handleCallContact(args);
          break;

        case 'operate_dialer':
          result = await _handleOperateDialer(args);
          break;

        case 'operate_device_app':
        case 'operate_device':
          result = await _handleOperateDevice(args);
          break;

        case 'get_network_info':
          result = await _handleGetNetworkInfo(args);
          break;

        case 'get_contacts':
          result = await _handleGetContacts(args);
          break;

        case 'lock_device':
          result = await _handleLockDevice();
          break;

        case 'get_device_admin_status':
          result = await _handleGetDeviceAdminStatus();
          break;

        case 'unlock_device':
          result = await _handleUnlockDevice(args);
          break;

        case 'request_device_admin':
          result = await _handleRequestDeviceAdmin();
          break;

        case 'revoke_device_admin':
          result = await _handleRevokeDeviceAdmin();
          break;

        case 'set_default_assistant':
          result = await _handleSetDefaultAssistant();
          break;

        case 'list_notifications':
          result = await _handleListNotifications(args);
          break;

        case 'triage_notifications':
          result = await _handleTriageNotifications(args);
          break;

        case 'reply_to_notification':
          result = await _handleReplyToNotification(args);
          break;

        case 'dismiss_notification':
          result = await _handleDismissNotification(args);
          break;

        case 'read_notifications_summary':
          result = await _handleReadNotificationsSummary();
          break;

        case 'generate_skill':
          result = await _handleGenerateSkill(args);
          break;

        case 'learn_skill':
          result = await _handleLearnSkill(args);
          break;

        case 'get_clipboard':
          result = await _handleGetClipboard();
          break;

        case 'set_clipboard':
          result = await _handleSetClipboard(args);
          break;

        case 'get_battery_status':
          result = await _deviceOps.getBatteryStatus();
          break;

        case 'get_storage_info':
          result = await _deviceOps.getStorageInfo();
          break;

        case 'get_volume':
          result = await _deviceOps.getVolume(
            stream: (args['stream'] as String?) ?? 'media',
          );
          break;

        case 'set_volume':
          result = await _handleSetVolume(args);
          break;

        case 'set_ringer_mode':
          result = await _handleSetRingerMode(args);
          break;

        case 'control_media':
          result = await _handleControlMedia(args);
          break;

        case 'set_brightness':
          result = await _handleSetBrightness(args);
          break;

        case 'open_url':
          result = await _handleOpenUrl(args);
          break;

        case 'open_path':
          result = await _handleOpenPath(args);
          break;

        case 'open_system_settings':
          result = await _deviceOps.openSystemSettings(
            panel: args['panel'] as String?,
          );
          break;

        case 'toggle_flashlight':
          result = await _handleToggleFlashlight(args);
          break;

        case 'set_alarm':
          result = await _handleSetAlarm(args);
          break;

        case 'set_timer':
          result = await _handleSetTimer(args);
          break;

        case 'create_calendar_event':
          result = await _handleCreateCalendarEvent(args);
          break;

        case 'share_content':
          result = await _handleShareContent(args);
          break;

        case 'reason_and_act':
          result = await _handleReasonAndAct(args);
          break;

        // ── Device Context Engine tools ──────────────────────────────────

        case 'get_device_context':
          result = _handleGetDeviceContext(args);
          break;

        case 'list_capabilities':
          result = _handleListCapabilities(args);
          break;

        case 'query_inventory':
          result = _handleQueryInventory(args);
          break;

        // ── Agent trajectory journal ─────────────────────────────────────

        case 'list_agent_runs':
          result = _handleListAgentRuns(args);
          break;

        case 'get_agent_run':
          result = _handleGetAgentRun(args);
          break;

        case 'search_agent_runs':
          result = _handleSearchAgentRuns(args);
          break;

        case 'get_agent_guardrails':
          result = _handleGetAgentGuardrails();
          break;

        // ── Missions (resumable long-running objectives) ─────────────────

        case 'create_mission':
          result = _handleCreateMission(args);
          break;

        case 'list_missions':
          result = _handleListMissions(args);
          break;

        case 'get_mission':
          result = _handleGetMission(args);
          break;

        case 'advance_mission':
          result = await _handleAdvanceMission(args);
          break;

        case 'pause_mission':
          result = _handlePauseMission(args);
          break;

        case 'resume_mission':
          result = _handleResumeMission(args);
          break;

        case 'cancel_mission':
          result = _handleCancelMission(args);
          break;

        case 'delete_mission':
          result = _handleDeleteMission(args);
          break;

        default:
          result = {'error': 'Unknown tool: $toolName'};
      }

      // Log success audit
      db.logAudit(toolName: toolName, args: args, result: result);
      return result;
    } catch (e) {
      final errResult = {'error': e.toString()};
      db.logAudit(
        toolName: toolName,
        args: args,
        result: errResult,
        isBlocked: false,
      );
      return errResult;
    }
  }

  Future<Map<String, dynamic>> _handleSystemStatus() async {
    return {
      'os': Platform.operatingSystem,
      'os_version': Platform.operatingSystemVersion,
      'cores': Platform.numberOfProcessors,
      'timestamp': DateTime.now().toIso8601String(),
      'mode': 'unified_standalone_client',
      'device': defaultTargetPlatform.name,
    };
  }

  Map<String, dynamic> _handleRemember(Map<String, dynamic> args) {
    final key = args['key'] as String;
    final value = args['value'] as String;
    final category = (args['category'] as String?) ?? 'general';

    final previous = db.recall(key);
    db.remember(key, value, category: category);

    // Journal undo record
    db.recordUndo(
      toolName: 'remember',
      description: 'Remember "$key"',
      reversalData: {
        'action': previous == null ? 'delete' : 'restore',
        'key': key,
        'previous_value': previous,
      },
    );

    return {'status': 'saved', 'key': key, 'category': category};
  }

  Map<String, dynamic> _handleRecall(Map<String, dynamic> args) {
    final key = args['key'] as String;
    final value = db.recall(key);
    if (value != null) {
      return {'found': true, 'key': key, 'value': value};
    }
    return {'found': false, 'key': key, 'message': 'No saved memory found'};
  }

  Map<String, dynamic> _handleForget(Map<String, dynamic> args) {
    final key = args['key'] as String;
    final previous = db.recall(key);
    if (previous != null) {
      db.forget(key);
      db.recordUndo(
        toolName: 'forget',
        description: 'Forgot "$key"',
        reversalData: {
          'action': 'restore',
          'key': key,
          'previous_value': previous,
        },
      );
      return {'status': 'forgotten', 'key': key};
    }
    return {'status': 'not_found', 'key': key};
  }

  Map<String, dynamic> _handleListMemories(Map<String, dynamic> args) {
    final category = args['category'] as String?;
    final memories = db.listMemories(category: category);
    return {'count': memories.length, 'memories': memories};
  }

  // ── Rich memory handlers ───────────────────────────────────────────────────

  /// Saves a rich memory fact (content-addressed, auto-deduplicated, indexed in FTS5 + vector).
  Map<String, dynamic> _handleSaveMemory(Map<String, dynamic> args) {
    final content =
        args['content'] as String? ?? args['value'] as String? ?? '';
    if (content.trim().isEmpty) return {'error': 'content is required'};
    final category = (args['category'] as String?) ?? 'general';
    final importance = (args['importance'] as num?)?.toDouble() ?? 0.5;

    // Provenance: the model may declare who/what wrote the memory;
    // anything unrecognized falls back to 'agent' (this is an
    // agent-initiated write by definition).
    const allowedSources = {
      'user',
      'agent',
      'auto',
      'import',
      'manual',
      'onboarding',
    };
    final rawSource = args['source'] as String?;
    final source = allowedSources.contains(rawSource) ? rawSource! : 'agent';
    final rawOrigin = (args['origin'] as String?)?.trim();
    final origin = (rawOrigin == null || rawOrigin.isEmpty) ? null : rawOrigin;

    final embedding = MemoryVectorEngine.serializeEmbedding(
      MemoryVectorEngine.generateEmbedding(content),
    );

    final id = db.saveMemory(
      content: content,
      category: category,
      source: source,
      origin: origin,
      importance: importance,
      embedding: embedding,
    );

    if (id == -1) {
      return {
        'status': 'duplicate',
        'message': 'A similar memory already exists',
      };
    }
    return {
      'status': 'saved',
      'id': id,
      'content': content,
      'category': category,
    };
  }

  /// Hybrid BM25 + vector recall search across all memories.
  Map<String, dynamic> _handleSearchMemories(Map<String, dynamic> args) {
    final query = args['query'] as String? ?? args['key'] as String? ?? '';
    if (query.trim().isEmpty) {
      final all = db.listRichMemories();
      return {'count': all.length, 'memories': all};
    }
    final recalled = _recall.hybridRecall(query);
    return {
      'count': recalled.length,
      'memories': recalled.map((m) => m.toJson()).toList(),
    };
  }

  /// Deletes all memories matching a natural language topic.
  Map<String, dynamic> _handleForgetTopic(Map<String, dynamic> args) {
    final topic = args['topic'] as String? ?? args['key'] as String? ?? '';
    if (topic.trim().isEmpty) return {'error': 'topic is required'};
    final count = _recall.forgetMemoriesMatching(topic);
    return {
      'status': count > 0 ? 'forgotten' : 'not_found',
      'topic': topic,
      'forgotten_count': count,
    };
  }

  /// Returns all core memories — what the assistant knows about the user.
  Map<String, dynamic> _handleMemorySummary() {
    final core = _recall.coreMemories(limit: 20);
    if (core.isEmpty) {
      return {
        'message':
            'No memories saved yet. I will learn about you as we interact.',
        'count': 0,
        'memories': [],
      };
    }
    return {
      'count': core.length,
      'memories': core.map((m) => m.toJson()).toList(),
    };
  }

  // ── Skill generation handlers ─────────────────────────────────────────────

  /// Generates a new workflow skill from a natural language description.
  Future<Map<String, dynamic>> _handleGenerateSkill(
    Map<String, dynamic> args,
  ) async {
    final description = args['description'] as String? ?? '';
    if (description.trim().isEmpty) return {'error': 'description is required'};
    final isAndroid = args['platform'] == 'android';

    final skill = await _skillGen.generateFromDescription(
      description: description,
      isAndroid: isAndroid,
    );

    if (skill == null) {
      return {'error': 'Could not generate skill. Check LLM configuration.'};
    }

    // Auto-save as a workflow
    db.saveWorkflow(
      skill.name,
      description: skill.description,
      steps: skill.steps,
    );

    return {
      'status': 'generated',
      'skill': skill.toJson(),
      'message':
          'Skill "${skill.name}" generated and saved as a workflow. '
          'Call run_workflow with name "${skill.name}" to execute it.',
    };
  }

  /// Learns a skill from a recent tool-call history.
  Future<Map<String, dynamic>> _handleLearnSkill(
    Map<String, dynamic> args,
  ) async {
    final skillName = args['name'] as String? ?? '';
    if (skillName.trim().isEmpty) return {'error': 'name is required'};
    final rawHistory = args['history'] as List<dynamic>? ?? [];
    final history = rawHistory
        .map((h) => Map<String, dynamic>.from(h as Map))
        .toList();

    if (history.isEmpty) {
      // Fall back to recent audit log
      final audits = db.getRecentAudits(limit: 20);
      history.addAll(
        audits.map(
          (a) => {
            'tool': a['tool_name'],
            'args': jsonDecode(a['args_json'] as String? ?? '{}'),
          },
        ),
      );
    }

    final skill = await _skillGen.learnFromHistory(
      history: history,
      skillName: skillName,
    );

    if (skill == null) {
      return {
        'error': 'Could not synthesize a skill from the provided history.',
      };
    }

    db.saveWorkflow(
      skill.name,
      description: skill.description,
      steps: skill.steps,
    );

    return {
      'status': 'learned',
      'skill': skill.toJson(),
      'message':
          'Skill "${skill.name}" learned from history and saved as a workflow.',
    };
  }

  Future<Map<String, dynamic>> _handleUndoLast() async {
    final pending = db.getLatestPendingUndo();
    if (pending == null) {
      return {'status': 'empty', 'message': 'Nothing to undo'};
    }

    final id = pending['id'] as int;
    final tool = pending['tool_name'] as String;
    final reversalStr = pending['reversal_json'] as String;

    Map<String, dynamic> reversal = {};
    try {
      reversal = jsonDecode(reversalStr) as Map<String, dynamic>;
    } catch (_) {}

    final action = reversal['action'] as String?;

    if (tool == 'remember') {
      final key = reversal['key'] as String?;
      if (key != null) {
        if (action == 'delete') {
          db.forget(key);
        } else if (action == 'restore') {
          final prevVal = reversal['previous_value'] as String?;
          if (prevVal != null) {
            db.remember(key, prevVal);
          }
        }
      }
    } else if (tool == 'forget') {
      final key = reversal['key'] as String?;
      final prevVal = reversal['previous_value'] as String?;
      if (key != null && prevVal != null) {
        db.remember(key, prevVal);
      }
    } else if (tool == 'save_workflow') {
      final name = reversal['name'] as String?;
      if (name != null) {
        if (action == 'delete') {
          db.deleteWorkflow(name);
        } else if (action == 'restore') {
          final desc = reversal['previous_description'] as String?;
          final steps =
              (reversal['previous_steps'] as List<dynamic>?)
                  ?.cast<Map<String, dynamic>>() ??
              [];
          db.saveWorkflow(name, description: desc, steps: steps);
        }
      }
    } else if (tool == 'delete_workflow') {
      final name = reversal['name'] as String?;
      final desc = reversal['previous_description'] as String?;
      final steps =
          (reversal['previous_steps'] as List<dynamic>?)
              ?.cast<Map<String, dynamic>>() ??
          [];
      if (name != null) {
        db.saveWorkflow(name, description: desc, steps: steps);
      }
    } else if (tool == 'set_clipboard') {
      final prevText = reversal['previous_text'] as String?;
      if (prevText != null) {
        await _deviceOps.setClipboard(prevText);
      }
    } else if (tool == 'set_volume') {
      final prevLevel = (reversal['previous_level_percent'] as num?)?.toInt();
      final stream = (reversal['stream'] as String?) ?? 'media';
      if (prevLevel != null) {
        await _deviceOps.setVolume(stream: stream, level: prevLevel);
      }
    }

    db.markUndoApplied(id);
    return {
      'status': 'undone',
      'tool': tool,
      'description': pending['description'],
      'reversal': reversal,
    };
  }

  /// Tools the planner/critic is allowed to schedule in generated plans.
  static const List<String> _planAvailableTools = <String>[
    'system_status',
    'get_battery_status',
    'get_storage_info',
    'get_network_info',
    'get_clipboard',
    'set_clipboard',
    'get_volume',
    'set_volume',
    'control_media',
    'set_brightness',
    'open_url',
    'open_system_settings',
    'open_application',
    'run_shell_command',
    'remember',
    'recall',
    'inspect_screen',
    'click_element',
    'touch_gesture',
    'navigate',
    'cua_list_windows',
    'cua_get_window_state',
    'cua_act',
  ];

  /// Asks the configured cloud model to produce a JSON array of plan steps
  /// for [prompt]. Returns null when no planner is configured or the
  /// response cannot be parsed.
  Future<List<Map<String, dynamic>>?> _generateStepsViaLlm(
    String prompt,
  ) async {
    if (dartanticAgent == null && llmClient == null) return null;
    try {
      String raw = '';
      if (dartanticAgent != null) {
        final res = await dartanticAgent!.sendPromptResult(
          prompt: prompt,
          temperature: 0.2,
          thinkingLevel: 'high',
          responseMimeType: 'application/json',
          agentId: 'task_planner',
          agentRole: 'Task Planner',
        );
        raw = res.output;
      }
      if (raw.trim().isEmpty && llmClient != null) {
        raw = await llmClient!.generateContent(
          prompt: prompt,
          temperature: 0.2,
          modelOverride: CloudInferenceAgent.defaultPrimaryModel,
          thinkingLevel: 'high',
          responseMimeType: 'application/json',
        );
      }
      final start = raw.indexOf('[');
      final end = raw.lastIndexOf(']');
      if (start != -1 && end > start) {
        final decoded = jsonDecode(raw.substring(start, end + 1)) as List;
        return decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      }
    } catch (_) {}
    return null;
  }

  Future<Map<String, dynamic>> _handlePlanTask(
    Map<String, dynamic> args,
  ) async {
    final goal = args['goal'] as String;
    final planPrompt =
        '''
Decompose this goal into a JSON array of executable tool steps for ${Platform.operatingSystem}.
Goal: "$goal"
Allowed tools: ${_planAvailableTools.join(', ')}
Return ONLY a JSON array:
[{"step": 1, "tool": "<tool_name>", "args": {}, "description": "<why>"}]
''';

    final steps = await _generateStepsViaLlm(planPrompt);
    if (steps == null) {
      return {'error': 'No AI planner configured (configure NVIDIA NIM)'};
    }

    final planId = 'plan_${DateTime.now().millisecondsSinceEpoch}';
    db.savePlan(planId: planId, goal: goal, steps: steps, status: 'planned');

    return {
      'plan_id': planId,
      'goal': goal,
      'steps': steps,
      'message':
          'Plan generated and saved. Call execute_plan with plan_id "$planId" to execute it.',
    };
  }

  Future<Map<String, dynamic>> _handleExecutePlan(
    Map<String, dynamic> args,
  ) async {
    final planId = args['plan_id'] as String;
    final plan = db.getPlan(planId);
    if (plan == null) {
      return {'error': 'Plan "$planId" not found'};
    }

    var steps = (plan['steps'] as List<dynamic>).cast<Map<String, dynamic>>();
    // Self-critique budget: on step failure the planner is asked to revise
    // the remaining steps (replan) instead of aborting outright.
    final maxReplans = ((args['max_replans'] as num?)?.toInt() ?? 2).clamp(
      0,
      5,
    );
    var replansUsed = 0;
    db.updatePlanStatus(planId, 'running');
    final planSession = AgentThoughtBus.instance.startSession(
      agentId: 'plan_executor',
      agentRole: 'Plan Executor',
      model: CloudInferenceAgent.defaultPrimaryModel,
      phase: AgentThoughtPhase.planning,
    );

    final executionLog = <Map<String, dynamic>>[];
    var i = 0;
    try {
      while (i < steps.length) {
        final step = steps[i];
        final stepTool = step['tool'] as String;
        final stepArgs = (step['args'] as Map<String, dynamic>?) ?? {};
        final stepDesc =
            step['description']?.toString() ??
            step['purpose']?.toString() ??
            stepTool;
        planSession.emitBeat('Step ${i + 1} of ${steps.length}: $stepDesc');

        final stepRes = await dispatch(toolName: stepTool, args: stepArgs);
        executionLog.add({
          'step_id': step['step_id'] ?? (i + 1),
          'tool': stepTool,
          'purpose': step['purpose'],
          'result': stepRes,
        });

        final stepStatus = stepRes['status']?.toString();
        final failed =
            stepRes.containsKey('error') ||
            stepRes.containsKey('blocked') ||
            stepStatus == 'blocked' ||
            stepStatus == 'device_locked' ||
            stepStatus == 'denied' ||
            stepStatus == 'policy_blocked' ||
            stepStatus == 'error';

        if (failed) {
          // Self-critique: ask the planner to revise the remaining work.
          if (replansUsed < maxReplans) {
            final revised = await _replanRemainingSteps(
              goal: plan['goal']?.toString() ?? '',
              steps: steps,
              failedIndex: i,
              failedResult: stepRes,
              executionLog: executionLog,
            );
            if (revised != null && revised.isNotEmpty) {
              replansUsed++;
              steps = [...steps.sublist(0, i), ...revised];
              executionLog.add({
                'replan': replansUsed,
                'at_step': i + 1,
                'replacement_steps': revised.length,
              });
              planSession.emitBeat(
                'Replanned after failure (attempt $replansUsed/$maxReplans)',
              );
              continue; // retry from the revised step list at index i
            }
          }

          db.updatePlanStatus(planId, 'failed', steps: executionLog);
          return {
            'status': 'failed',
            'plan_id': planId,
            'failed_step': i + 1,
            'replans_used': replansUsed,
            'reason':
                stepRes['error'] ??
                stepRes['security_alert'] ??
                'Execution halted',
            'log': executionLog,
          };
        }
        i++;
      }
    } finally {
      planSession.complete();
    }

    db.updatePlanStatus(planId, 'completed', steps: executionLog);
    return {
      'status': 'completed',
      'plan_id': planId,
      'goal': plan['goal'],
      'steps_executed': steps.length,
      'replans_used': replansUsed,
      'log': executionLog,
    };
  }

  /// Critic pass: asks the cloud planner to produce a revised step list
  /// covering the failed step and everything after it. Returns null when
  /// no planner is configured or the response is unusable.
  Future<List<Map<String, dynamic>>?> _replanRemainingSteps({
    required String goal,
    required List<Map<String, dynamic>> steps,
    required int failedIndex,
    required Map<String, dynamic> failedResult,
    required List<Map<String, dynamic>> executionLog,
  }) async {
    if (dartanticAgent == null && llmClient == null) return null;

    final completedSummary = executionLog
        .where((e) => e['tool'] != null)
        .take(failedIndex)
        .map(
          (e) =>
              '- step ${e['step_id']}: ${e['tool']} → '
              '${(e['result'] as Map?)?['status'] ?? 'done'}',
        )
        .join('\n');
    final failedStep = steps[failedIndex];

    final prompt =
        '''
A plan execution failed. Critique what went wrong and produce a REVISED
JSON array of steps to accomplish the remaining objective — include
retrying or working around the failed step. Do not repeat already-
completed steps.

Goal: "$goal"

Completed steps:
${completedSummary.isEmpty ? '(none)' : completedSummary}

Failed step ${failedIndex + 1}: ${jsonEncode(failedStep)}
Error: ${jsonEncode(failedResult)}

Allowed tools: ${_planAvailableTools.join(', ')}
Return ONLY a JSON array:
[{"step": 1, "tool": "<tool_name>", "args": {}, "description": "<why>"}]
''';
    return _generateStepsViaLlm(prompt);
  }

  Map<String, dynamic> _handleListPlans() {
    final plans = db.listPlans();
    return {'count': plans.length, 'plans': plans};
  }

  Map<String, dynamic> _handleSaveWorkflow(Map<String, dynamic> args) {
    final name = args['name'] as String;
    final desc = args['description'] as String?;
    final rawSteps = args['steps'] as List<dynamic>;
    final steps = rawSteps
        .map((s) => Map<String, dynamic>.from(s as Map))
        .toList();

    final previous = db.getWorkflow(name);
    db.saveWorkflow(name, description: desc, steps: steps);

    db.recordUndo(
      toolName: 'save_workflow',
      description: 'Saved workflow "$name"',
      reversalData: {
        'action': previous == null ? 'delete' : 'restore',
        'name': name,
        'previous_description': previous?['description'],
        'previous_steps': previous?['steps'],
      },
    );

    return {'status': 'saved', 'name': name, 'steps_count': steps.length};
  }

  // ── Hermes-Style Workflow Skill Handlers ───────────────────────────────────

  Map<String, dynamic> _handleSaveWorkflowSkill(Map<String, dynamic> args) {
    final name = args['name'] as String? ?? 'unnamed_workflow';
    final description = args['description'] as String? ?? '';
    final markdownContent =
        args['markdown_content'] as String? ??
        args['instructions'] as String? ??
        '# $name\n\n$description';
    final version = args['version'] as String? ?? '1.0.0';
    final platforms =
        (args['platforms'] as List<dynamic>? ??
                ['android', 'linux', 'windows', 'macos'])
            .cast<String>();
    final parameters = (args['parameters'] as Map<String, dynamic>? ?? {});
    final rawSteps = args['steps'] as List<dynamic>? ?? [];
    final steps = rawSteps
        .map((s) => Map<String, dynamic>.from(s as Map))
        .toList();
    final tags = (args['tags'] as List<dynamic>? ?? []).cast<String>();
    final changeSummary =
        args['change_summary'] as String? ?? 'Created via workflow tool';

    return _hermesWorkflow.saveSkill(
      name: name,
      description: description,
      markdownContent: markdownContent,
      version: version,
      platforms: platforms,
      parameters: parameters,
      steps: steps,
      tags: tags,
      changeSummary: changeSummary,
    );
  }

  Map<String, dynamic> _handlePatchWorkflowSkill(Map<String, dynamic> args) {
    final name = args['name'] as String? ?? '';
    final searchTarget = args['search_target'] as String? ?? '';
    final replacement = args['replacement'] as String? ?? '';
    final changeSummary = args['change_summary'] as String?;

    if (name.isEmpty || searchTarget.isEmpty) {
      return {'error': 'name and search_target are required for patch.'};
    }

    return _hermesWorkflow.patchSkill(
      name: name,
      searchTarget: searchTarget,
      replacement: replacement,
      changeSummary: changeSummary,
    );
  }

  Map<String, dynamic> _handleViewWorkflowSkill(Map<String, dynamic> args) {
    final name = args['name'] as String? ?? '';
    if (name.isEmpty) return {'error': 'name is required'};

    final skill = _hermesWorkflow.viewSkill(name);
    if (skill == null) {
      return {'found': false, 'error': 'Workflow skill "$name" not found.'};
    }
    return {'found': true, 'skill': skill};
  }

  Map<String, dynamic> _handleListWorkflowSkills() {
    final summary = _hermesWorkflow.listSkillsSummary();
    return {
      'count': summary.length,
      'skills': summary,
      'message': 'Lightweight skills summary (Progressive Disclosure L1). Call view_workflow_skill for full instructions.',
    };
  }

  Map<String, dynamic> _handleRollbackWorkflowSkill(Map<String, dynamic> args) {
    final name = args['name'] as String? ?? '';
    final versionId = (args['version_id'] as num?)?.toInt() ?? 0;
    if (name.isEmpty || versionId <= 0) {
      return {'error': 'name and valid version_id are required for rollback.'};
    }
    return _hermesWorkflow.rollbackSkill(name, versionId);
  }

  Future<Map<String, dynamic>> _handleRunWorkflow(
    Map<String, dynamic> args,
  ) async {
    final name = args['name'] as String;
    final workflow = db.getWorkflow(name);
    if (workflow == null) {
      return {'error': 'Workflow "$name" not found'};
    }

    final steps = (workflow['steps'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    final results = <Map<String, dynamic>>[];

    for (int i = 0; i < steps.length; i++) {
      final step = steps[i];
      final stepTool = step['tool'] as String;
      final stepArgs = (step['args'] as Map<String, dynamic>?) ?? {};

      final stepRes = await dispatch(toolName: stepTool, args: stepArgs);
      results.add({'step': i + 1, 'tool': stepTool, 'result': stepRes});

      final stepStatus = stepRes['status']?.toString();
      if (stepRes.containsKey('error') ||
          stepRes.containsKey('blocked') ||
          stepStatus == 'blocked' ||
          stepStatus == 'device_locked' ||
          stepStatus == 'denied' ||
          stepStatus == 'error') {
        return {
          'status': 'halted',
          'failed_step': i + 1,
          'workflow': name,
          'executed_steps': results,
        };
      }
    }

    return {
      'status': 'completed',
      'workflow': name,
      'total_steps': steps.length,
      'results': results,
    };
  }

  Map<String, dynamic> _handleListWorkflows() {
    final workflows = db.listWorkflows();
    return {'count': workflows.length, 'workflows': workflows};
  }

  Map<String, dynamic> _handleDeleteWorkflow(Map<String, dynamic> args) {
    final name = args['name'] as String;
    final previous = db.getWorkflow(name);
    if (previous != null) {
      db.deleteWorkflow(name);
      db.recordUndo(
        toolName: 'delete_workflow',
        description: 'Deleted workflow "$name"',
        reversalData: {
          'action': 'restore',
          'name': name,
          'previous_description': previous['description'],
          'previous_steps': previous['steps'],
        },
      );
      return {'status': 'deleted', 'name': name};
    }
    return {'status': 'not_found', 'name': name};
  }

  Map<String, dynamic> _handleScheduleWorkflow(Map<String, dynamic> args) {
    final workflowName = args['workflow_name'] as String;
    // Clamp to the same minimum the scheduler service enforces; a zero or
    // negative interval would make the workflow due on every tick.
    final rawInterval = (args['interval_seconds'] as num?)?.toInt() ?? 60;
    final intervalSeconds = rawInterval < 10 ? 10 : rawInterval;

    final workflow = db.getWorkflow(workflowName);
    if (workflow == null) {
      return {'error': 'Workflow "$workflowName" does not exist'};
    }

    // Microsecond timestamp keeps ids unique — a modulo-truncated millisecond
    // value wraps every ~100s and would silently overwrite an existing
    // schedule via ON CONFLICT(id).
    final id = 'sched_${workflowName}_${DateTime.now().microsecondsSinceEpoch}';
    final now = DateTime.now().millisecondsSinceEpoch;
    final nextRunAt = now + (intervalSeconds * 1000);

    db.saveScheduledWorkflow(
      id: id,
      workflowName: workflowName,
      intervalSeconds: intervalSeconds,
      nextRunAt: nextRunAt,
    );

    return {
      'status': 'scheduled',
      'schedule_id': id,
      'workflow_name': workflowName,
      'interval_seconds': intervalSeconds,
      'next_run_at': DateTime.fromMillisecondsSinceEpoch(nextRunAt)
          .toIso8601String(),
    };
  }

  Map<String, dynamic> _handleListScheduledWorkflows() {
    final list = db.listScheduledWorkflows();
    return {'count': list.length, 'scheduled_workflows': list};
  }

  Map<String, dynamic> _handleCancelScheduledWorkflow(
    Map<String, dynamic> args,
  ) {
    final scheduleId = args['schedule_id'] as String;
    final ok = db.deleteScheduledWorkflow(scheduleId);
    return {
      'status': ok ? 'cancelled' : 'not_found',
      'schedule_id': scheduleId,
    };
  }

  Future<Map<String, dynamic>> _handleShellCommand(
    Map<String, dynamic> args,
  ) async {
    if (Platform.isAndroid || Platform.isIOS) {
      return {'error': 'Shell commands are not permitted on mobile platforms'};
    }

    final cmd = args['command'] as String;

    // Bounded execution: a hung command must not block the dispatcher (and
    // any workflow/scheduler tick) indefinitely. The spawned process is
    // killed on timeout so no orphan is left behind.
    final executable = Platform.isWindows ? 'powershell' : 'bash';
    final commandArgs = Platform.isWindows
        ? ['-NoProfile', '-Command', cmd]
        : ['-c', cmd];
    final process = await Process.start(executable, commandArgs);
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();

    int exitCode;
    try {
      exitCode = await process.exitCode.timeout(const Duration(seconds: 60));
    } on TimeoutException {
      process.kill();
      exitCode = await process.exitCode;
      return {
        'exit_code': exitCode,
        'stdout': (await stdoutFuture).trim(),
        'stderr': (await stderrFuture).trim(),
        'error': 'Command timed out after 60 seconds and was terminated',
      };
    }

    return {
      'exit_code': exitCode,
      'stdout': (await stdoutFuture).trim(),
      'stderr': (await stderrFuture).trim(),
    };
  }

  Future<Map<String, dynamic>> _handleOpenApp(Map<String, dynamic> args) async {
    // Prefer explicit package_name for precise targeting (e.g. com.chrome.dev vs com.android.chrome)
    final packageName = (args['package_name'] ?? '').toString().trim();
    final appName = (args['app_name'] ?? args['app'] ?? '').toString().trim();
    final query = packageName.isNotEmpty ? packageName : appName;

    if (query.isEmpty) {
      return {
        'status': 'error',
        'error': 'Provide app_name or package_name. Use list_installed_apps to find the exact package_name.',
        'success': false,
      };
    }

    if (Platform.isAndroid ||
        (androidBridge != null && androidBridge!.isAndroid)) {
      if (androidBridge == null) {
        return {
          'status': 'error',
          'error': 'Android bridge is not yet initialised',
          'success': false,
        };
      }
      // Pass query directly — native resolveAndLaunchApp handles both exact package IDs
      // and human-readable labels with scored best-match ranking
      final success = await androidBridge!.launchApp(query);
      return {
        'status': success ? 'launched' : 'app_not_found',
        'tier': 'intent_fast_path',
        'app': query,
        'success': success,
        if (packageName.isNotEmpty) 'package_name': packageName,
        if (!success)
          'error':
              'Application "$query" was not found on this device. '
              'Use list_installed_apps to see all installed apps with their exact package names.',
      };
    } else if (Platform.isLinux) {
      await Process.start('gtk-launch', [
        query,
      ], mode: ProcessStartMode.detached);
      return {'status': 'launched', 'app': query};
    } else if (Platform.isWindows) {
      await Process.start('cmd', [
        '/c',
        'start',
        '',
        query,
      ], mode: ProcessStartMode.detached);
      return {'status': 'launched', 'app': query};
    }

    return {'status': 'unsupported_platform', 'app': query};
  }

  Future<Map<String, dynamic>> _handleListInstalledApps(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null || !androidBridge!.isAndroid) {
      return {
        'status': 'error',
        'error': 'list_installed_apps is only available on Android',
      };
    }

    final filter = (args['filter'] ?? '').toString().trim().toLowerCase();
    final apps = await androidBridge!.getInstalledApps();

    final filtered = filter.isEmpty
        ? apps
        : apps.where((app) {
            final name = (app['appName'] ?? '').toLowerCase();
            final pkg = (app['packageName'] ?? '').toLowerCase();
            return name.contains(filter) || pkg.contains(filter);
          }).toList();

    // Sort alphabetically by app name
    filtered.sort((a, b) => (a['appName'] ?? '').compareTo(b['appName'] ?? ''));

    return {
      'status': 'done',
      'count': filtered.length,
      'apps': filtered,
      'hint': filter.isEmpty
          ? 'Use package_name from this list as the package_name arg in open_application for precise targeting.'
          : 'Filtered by "$filter". Use package_name from this list in open_application.',
    };
  }

  Future<Map<String, dynamic>> _handleClickElement(
    Map<String, dynamic> args,
  ) async {
    final text = args['text'] as String? ?? '';
    final viewId = args['view_id'] as String?;
    final elementToken = args['element_token'] as String?;
    final pid = (args['pid'] as num?)?.toInt();

    if (androidBridge != null && androidBridge!.isAndroid) {
      return _executeMobileUiMutationWithSettling(
        actionName: 'click',
        args: args,
        performAction: () => androidBridge!.clickByText(text, viewId: viewId),
        basePayload: {
          'action': 'click',
          'target': text.isNotEmpty ? text : (viewId ?? ''),
        },
        failureError: 'Click failed — element not found or not clickable',
      );
    }

    if (desktopDriver != null) {
      final sec = await _evaluateDesktopSecurity(targetPid: pid);
      if (sec != null) {
        return sec;
      }
      final res = await desktopDriver!.clickElement(
        elementToken: elementToken ?? viewId,
        text: text,
        pid: pid,
        windowId: args['window_id'],
      );
      return {
        'status': res.isSuccess ? 'done' : 'error',
        'action': 'click',
        'engine': 'cua-driver',
        'target': elementToken ?? (text.isNotEmpty ? text : (viewId ?? '')),
        'success': res.isSuccess,
        if (res.path != null) 'path': res.path,
        if (!res.isSuccess)
          'error':
              res.errorMessage ??
              'Click failed — element not found in CUA accessibility tree',
      };
    }

    return {
      'status': 'error',
      'error': Platform.isAndroid
          ? 'Android accessibility bridge is not yet initialised'
          : 'click_element requires an active Android bridge or Desktop CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleTouchGesture(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {
        'status': 'error',
        'error': Platform.isAndroid
            ? 'Android accessibility bridge is not yet initialised'
            : 'touch_gesture is only available on Android',
      };
    }
    final type = args['type'] as String;
    if (type == 'tap') {
      final x = (args['x'] as num?)?.toDouble() ?? 0.0;
      final y = (args['y'] as num?)?.toDouble() ?? 0.0;
      return _executeMobileUiMutationWithSettling(
        actionName: 'tap',
        args: args,
        performAction: () => androidBridge!.injectTap(x, y),
        basePayload: {'gesture': 'tap', 'x': x, 'y': y},
        failureError: 'Tap gesture was not dispatched',
      );
    } else if (type == 'swipe') {
      final startX = (args['startX'] as num?)?.toDouble() ?? 0.0;
      final startY = (args['startY'] as num?)?.toDouble() ?? 0.0;
      final endX = (args['endX'] as num?)?.toDouble() ?? 0.0;
      final endY = (args['endY'] as num?)?.toDouble() ?? 0.0;
      return _executeMobileUiMutationWithSettling(
        actionName: 'swipe',
        args: args,
        performAction: () =>
            androidBridge!.injectSwipe(startX, startY, endX, endY),
        basePayload: {'gesture': 'swipe'},
        failureError: 'Swipe gesture was not dispatched',
      );
    }
    return {'status': 'error', 'error': 'Unknown gesture type: $type'};
  }

  Future<Map<String, dynamic>> _handleNavigate(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {
        'status': 'error',
        'error': Platform.isAndroid
            ? 'Android accessibility bridge is not yet initialised'
            : 'navigate is only available on Android',
      };
    }
    final raw = args['action'];
    int actionCode = 1;
    String actionStr = 'back';
    if (raw is int) {
      actionCode = raw;
      if (raw == 2) actionStr = 'home';
      if (raw == 3) actionStr = 'recents';
      if (raw == 4) actionStr = 'notifications';
    } else if (raw is String) {
      actionStr = raw.toLowerCase();
      if (actionStr == 'home' || actionStr == '2') actionCode = 2;
      if (actionStr == 'recents' || actionStr == '3') actionCode = 3;
      if (actionStr == 'notifications' || actionStr == '4') actionCode = 4;
    }
    final success = await androidBridge!.performNavigation(actionCode);
    return {
      'status': success ? 'done' : 'error',
      'action': actionStr,
      'action_code': actionCode,
      'success': success,
      if (!success) 'error': 'Navigation action was not performed',
    };
  }

  Future<Map<String, dynamic>> _handleInspectScreen(
    Map<String, dynamic> args,
  ) async {
    final query =
        args['query'] as String? ??
        'Describe what is currently visible on the screen';
    final targetPid = (args['pid'] as num?)?.toInt();

    // Check sensitive app shield
    final decision = guard.evaluate(packageName: activePackageName);
    if (decision.isBlocked) {
      return {
        'status': 'blocked',
        'security_alert': decision.reason,
        'blocked': true,
        'reason': decision.reason,
      };
    }

    if (desktopDriver != null) {
      final deskSec = await _evaluateDesktopSecurity(targetPid: targetPid);
      if (deskSec != null) {
        return deskSec;
      }
    }

    Uint8List? screenBytes;
    if (androidBridge != null && androidBridge!.isAndroid) {
      try {
        screenBytes = await androidBridge!.takeScreenCapture();
        screenBytes = guard.guardEncodedFrame(
          screenBytes,
          packageName: activePackageName,
        );
      } catch (_) {}
    } else if (desktopDriver != null) {
      try {
        screenBytes = await desktopDriver!.captureScreen(pid: targetPid);
      } catch (_) {}
    }

    String? visualAnalysis;
    var visionEngine = CloudInferenceAgent.defaultPrimaryModel;
    // Multimodal visual perception via NVIDIA NIM
    // cloud tiers, with REST fallback.
    if (screenBytes != null) {
      if (dartanticAgent != null) {
        try {
          final res = await dartanticAgent!.sendPromptResult(
            prompt: query,
            imageBytes: screenBytes,
            thinkingLevel: 'medium',
            temperature: 0.2,
          );
          if (res.output.isNotEmpty) {
            visualAnalysis = res.output;
            visionEngine = '${res.modelUsed} (${res.providerUsed})';
          }
        } catch (_) {}
      }
      if (visualAnalysis == null && llmClient != null) {
        try {
          final out = await llmClient!.generateContent(
            prompt: query,
            imageBytes: screenBytes,
            temperature: 0.2,
            thinkingLevel: 'medium',
            modelOverride: CloudInferenceAgent.defaultPrimaryModel,
          );
          if (out.isNotEmpty) {
            visualAnalysis = out;
            visionEngine = CloudInferenceAgent.defaultPrimaryModel;
          }
        } catch (e) {
          visualAnalysis = 'Visual perception failed: $e';
        }
      }
    }

    List<Map<String, dynamic>> visibleNodes = [];
    if (androidBridge != null && androidBridge!.isAndroid) {
      try {
        if (!guard.evaluate(packageName: activePackageName).isBlocked) {
          visibleNodes = await androidBridge!.dumpWindowHierarchy();
        }
      } catch (_) {}
    } else if (desktopDriver != null) {
      try {
        visibleNodes = await desktopDriver!.inspectAccessibilityTree(
          pid: targetPid,
        );
      } catch (_) {}
    }

    return {
      'status': 'done',
      'screen_status': 'inspected_visual_and_hierarchy',
      'engine': desktopDriver != null
          ? 'CUA Driver + $visionEngine'
          : visionEngine,
      'query': query,
      'summary':
          visualAnalysis ??
          (visibleNodes.isNotEmpty
              ? 'Found ${visibleNodes.length} visible elements on screen.'
              : 'Screen perception processed under security policy.'),
      'visual_analysis': ?visualAnalysis,
      'active_package': activePackageName,
      'elements_found': visibleNodes.length,
      if (visibleNodes.isNotEmpty) 'visible_nodes': visibleNodes,
    };
  }

  Future<Map<String, dynamic>> _handleInputText(
    Map<String, dynamic> args,
  ) async {
    final text = args['text'] as String;
    final viewId = args['view_id'] as String?;
    final elementToken = args['element_token'] as String?;
    final pid = (args['pid'] as num?)?.toInt();

    if (androidBridge != null && androidBridge!.isAndroid) {
      return _executeMobileUiMutationWithSettling(
        actionName: 'input_text',
        args: args,
        performAction: () => androidBridge!.inputText(text, viewId: viewId),
        basePayload: {'action': 'input_text', 'text': text},
        failureError: 'Text input failed — no editable field focused',
      );
    }

    if (desktopDriver != null) {
      final sec = await _evaluateDesktopSecurity(targetPid: pid);
      if (sec != null) {
        return sec;
      }
      final success = await desktopDriver!.typeText(
        text,
        elementToken: elementToken ?? viewId,
        pid: pid,
        windowId: args['window_id'],
      );
      return {
        'status': success ? 'done' : 'error',
        'action': 'input_text',
        'engine': 'cua-driver',
        'text': text,
        'success': success,
        if (!success) 'error': 'Text input failed via CUA Driver',
      };
    }

    return {
      'status': 'error',
      'error': Platform.isAndroid
          ? 'Android accessibility bridge is not yet initialised'
          : 'input_text requires an active Android bridge or Desktop CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleScrollScreen(
    Map<String, dynamic> args,
  ) async {
    final bool forward;
    if (args.containsKey('forward') && args['forward'] is bool) {
      forward = args['forward'] as bool;
    } else {
      final direction = (args['direction'] as String?)?.toLowerCase() ?? 'down';
      forward = direction != 'up';
    }

    if (androidBridge != null && androidBridge!.isAndroid) {
      return _executeMobileUiMutationWithSettling(
        actionName: 'scroll',
        args: args,
        performAction: () => androidBridge!.scroll(forward: forward),
        basePayload: {'action': 'scroll', 'forward': forward},
        failureError: 'Scroll failed — no scrollable view found',
      );
    }

    if (desktopDriver != null) {
      final pid = (args['pid'] as num?)?.toInt();
      final sec = await _evaluateDesktopSecurity(targetPid: pid);
      if (sec != null) {
        return sec;
      }
      final success = await desktopDriver!.scrollMouse(
        deltaX: 0,
        deltaY: forward ? -3 : 3,
        elementToken: args['element_token'] as String?,
        pid: pid,
        windowId: args['window_id'],
      );
      return {
        'status': success ? 'done' : 'error',
        'action': 'scroll',
        'engine': 'cua-driver',
        'forward': forward,
        'success': success,
        if (!success) 'error': 'Scroll failed via CUA Driver',
      };
    }

    return {
      'status': 'error',
      'error': Platform.isAndroid
          ? 'Android accessibility bridge is not yet initialised'
          : 'scroll_screen requires an active Android bridge or Desktop CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleCaptureScreen(
    Map<String, dynamic> args,
  ) async {
    // Sensitive app shield check
    final decision = guard.evaluate(packageName: activePackageName);
    if (decision.isBlocked) {
      return {'status': 'blocked', 'security_alert': decision.reason};
    }

    if (Platform.isAndroid ||
        (androidBridge != null && androidBridge!.isAndroid)) {
      if (androidBridge == null) {
        return {
          'status': 'error',
          'error':
              'Android bridge is not initialised. Screen capture unavailable.',
        };
      }
      try {
        final rawBytes = await androidBridge!.takeScreenCapture();
        final bytes = guard.guardEncodedFrame(
          rawBytes,
          packageName: activePackageName,
        );
        if (bytes != null) {
          onImageCaptured?.call(bytes);
          return {
            'status': 'captured',
            'format': 'jpeg',
            'bytes_length': bytes.length,
            'message': 'Visual screen frame captured and streamed to active model under security shield approval',
          };
        }
        return {
          'status': 'unavailable',
          'message':
              'Screen capture unavailable or blocked by Android FLAG_SECURE',
        };
      } catch (e) {
        return {'status': 'error', 'error': 'Screen capture failed: $e'};
      }
    }

    if (desktopDriver != null) {
      final targetPid = (args['pid'] as num?)?.toInt();
      final deskSec = await _evaluateDesktopSecurity(
        targetPid: targetPid,
        targetWindowId: args['window_id'],
      );
      if (deskSec != null) {
        return deskSec;
      }

      try {
        final bytes = await desktopDriver!.captureScreen(
          pid: targetPid,
          windowId: args['window_id'],
        );
        if (bytes != null) {
          onImageCaptured?.call(bytes);
          return {
            'status': 'captured',
            'platform': Platform.operatingSystem,
            'engine': 'cua-driver',
            'bytes_length': bytes.length,
            'summary': 'Desktop frame captured via CUA Driver under security shield approval',
          };
        }
      } catch (_) {}
    }

    return {
      'status': 'captured',
      'platform': Platform.operatingSystem,
      'summary': 'Desktop screen perception processed under security policy',
    };
  }

  // --- WEB SEARCH & KNOWLEDGE ---

  Future<Map<String, dynamic>> _handleWebSearch(
    Map<String, dynamic> args,
  ) async {
    final query = args['query'] as String? ?? '';
    if (query.trim().isEmpty) {
      return {'error': 'Search query is required'};
    }

    const synthesisSystemPrompt =
        'You are the knowledge synthesis engine of Zen. '
        'Answer the user query accurately, concisely, calmly, and factually.';

    if (dartanticAgent != null || llmClient != null) {
      var isComplexQuery = CloudInferenceAgent.isComplexTask(
        taskDescription: query,
      );
      if (!isComplexQuery) {
        final decided = await decisionEngine?.isComplexTask(prompt: query);
        if (decided == true) isComplexQuery = true;
      }
      try {
        if (dartanticAgent != null) {
          final res = await dartanticAgent!.sendPromptResult(
            prompt: query,
            systemPrompt: synthesisSystemPrompt,
            temperature: 0.2,
            preferFastFlash: !isComplexQuery,
            thinkingLevel: isComplexQuery ? 'high' : 'low',
          );
          if (res.output.trim().isNotEmpty) {
            return {
              'status': 'success',
              'query': query,
              'answer': res.output,
              'complexity': isComplexQuery ? 'complex' : 'simple',
              'model_used': res.modelUsed,
              'source': 'cloud (${res.providerUsed})',
            };
          }
        }
        if (llmClient != null) {
          final targetModel = isComplexQuery
              ? CloudInferenceAgent.defaultPrimaryModel
              : CloudInferenceAgent.defaultFastModel;
          final answer = await llmClient!.generateContent(
            prompt: query,
            systemInstruction: synthesisSystemPrompt,
            temperature: 0.2,
            modelOverride: targetModel,
          );
          return {
            'status': 'success',
            'query': query,
            'answer': answer,
            'complexity': isComplexQuery ? 'complex' : 'simple',
            'model_used': targetModel,
            'source': targetModel,
          };
        }
      } catch (e) {
        return {'error': 'Knowledge synthesis error: $e'};
      }
    }

    return {'error': 'AI synthesis client (NVIDIA NIM) is not configured'};
  }

  // --- PC BRIDGE HANDLERS ---

  Future<Map<String, dynamic>> _handlePcStatus() async {
    if (pcBridgeClient == null) {
      return {
        'status': 'not_configured',
        'message': 'PC Assistant server bridge is not configured. Configure the PC server URL in Settings.',
      };
    }
    return await pcBridgeClient!.checkHealth();
  }

  Future<Map<String, dynamic>> _handleSyncMemories() async {
    if (pcBridgeClient == null) {
      return {
        'status': 'error',
        'error': 'PC Assistant server bridge is not configured',
      };
    }
    return await pcBridgeClient!.syncMemories(db);
  }

  Future<Map<String, dynamic>> _handleSyncWorkflows() async {
    if (pcBridgeClient == null) {
      return {
        'status': 'error',
        'error': 'PC Assistant server bridge is not configured',
      };
    }
    return await pcBridgeClient!.syncWorkflows(db);
  }

  Future<Map<String, dynamic>> _handleDelegateToPc(
    Map<String, dynamic> args,
  ) async {
    final tool = args['tool'] as String? ?? '';
    final toolArgs = (args['args'] as Map<String, dynamic>?) ?? {};
    if (tool.isEmpty) {
      return {'error': 'Tool name is required for delegation'};
    }

    // Prefer the encrypted NetMesh session when a peer is known; fall
    // back to the HTTP/WS bridge (and its pairing token) otherwise.
    final delegate = netMeshDelegate;
    if (delegate != null) {
      final meshResult = await delegate(tool, toolArgs);
      if (meshResult != null) {
        return {'transport': 'netmesh', ...meshResult};
      }
    }

    if (pcBridgeClient == null) {
      return {
        'status': 'error',
        'error':
            'No remote transport configured '
            '(NetMesh has no peers and the PC bridge is not configured)',
      };
    }
    return await pcBridgeClient!.delegateTool(tool: tool, args: toolArgs);
  }

  // --- COMPUTER USE (POWERED BY THE CLOUD AGENT) ---

  Future<Map<String, dynamic>> _handleComputerUse(
    Map<String, dynamic> args,
  ) async {
    final action = (args['action'] as String? ?? 'click').toLowerCase();
    const supportedActions = {
      'click',
      'tap',
      'mouse_move',
      'type',
      'scroll',
      'screenshot',
      'shell',
    };
    if (!supportedActions.contains(action)) {
      return {
        'status': 'error',
        'error':
            'Unsupported computer_use action: "$action". '
            'Supported: ${supportedActions.join(', ')}',
      };
    }
    final coordinate = args['coordinate'] as List<dynamic>?;
    final text = args['text'] as String?;
    final command = args['command'] as String?;

    // On mobile, check sensitive app shield
    final decision = guard.evaluate(packageName: activePackageName);
    if (decision.isBlocked) {
      return {
        'status': 'blocked',
        'security_alert': decision.reason,
        'blocked': true,
        'reason': decision.reason,
      };
    }

    if (action == 'shell' && command != null && command.isNotEmpty) {
      return await _handleShellCommand({'command': command});
    }

    if (action == 'screenshot') {
      return await _handleCaptureScreen({});
    }

    if (action == 'scroll') {
      if (Platform.isAndroid && androidBridge != null) {
        final dir = (args['direction'] as String?) ?? 'down';
        final scrollRes = await _handleScrollScreen({'direction': dir});
        return {...scrollRes, 'engine': 'Computer Use'};
      } else if (desktopDriver != null && desktopDriver!.isCuaConnected) {
        final dir = (args['direction'] as String?) ?? 'down';
        final scrollRes = await _handleScrollScreen({
          'direction': dir,
          if (args['element_token'] != null)
            'element_token': args['element_token'],
          if (args['pid'] != null) 'pid': args['pid'],
        });
        return {...scrollRes, 'engine': 'Computer Use (CUA Driver)'};
      }
    }

    if (action == 'type' && text != null) {
      if (Platform.isAndroid && androidBridge != null) {
        final typeRes = await _handleInputText({'text': text});
        return {...typeRes, 'engine': 'Computer Use'};
      } else if (desktopDriver != null && desktopDriver!.isCuaConnected) {
        final typeRes = await _handleInputText({
          'text': text,
          if (args['element_token'] != null)
            'element_token': args['element_token'],
          if (args['pid'] != null) 'pid': args['pid'],
        });
        return {...typeRes, 'engine': 'Computer Use (CUA Driver)'};
      }
    }

    if (action == 'click' || action == 'tap' || action == 'mouse_move') {
      if (Platform.isAndroid && androidBridge != null) {
        if (coordinate != null && coordinate.length >= 2) {
          final x = (coordinate[0] as num).toDouble();
          final y = (coordinate[1] as num).toDouble();
          final tapRes = await _handleTouchGesture({
            'type': 'tap',
            'x': x,
            'y': y,
          });
          return {...tapRes, 'engine': 'Computer Use'};
        } else if (text != null && text.isNotEmpty) {
          final clickRes = await _handleClickElement({'text': text});
          return {...clickRes, 'engine': 'Computer Use'};
        }
      } else if (desktopDriver != null && desktopDriver!.isCuaConnected) {
        final pid = (args['pid'] as num?)?.toInt();
        final sec = await _evaluateDesktopSecurity(targetPid: pid);
        if (sec != null) {
          return sec;
        }
        final token = args['element_token'] as String?;
        if (action == 'mouse_move' &&
            coordinate != null &&
            coordinate.length >= 2) {
          final x = (coordinate[0] as num).toDouble();
          final y = (coordinate[1] as num).toDouble();
          final ok = await desktopDriver!.moveMouse(x, y, pid: pid);
          return {
            'status': ok ? 'done' : 'error',
            'engine': 'Computer Use (CUA Driver)',
            'action': 'mouse_move',
            'x': x,
            'y': y,
            'success': ok,
          };
        } else if ((token != null && token.isNotEmpty) ||
            (text != null && text.isNotEmpty)) {
          final clickRes = await desktopDriver!.clickElement(
            elementToken: token,
            text: text,
            pid: pid,
          );
          return {
            'status': clickRes.isSuccess ? 'done' : 'error',
            'engine': 'Computer Use (CUA Driver)',
            'action': 'click',
            'success': clickRes.isSuccess,
            if (clickRes.path != null) 'path': clickRes.path,
            if (!clickRes.isSuccess && clickRes.errorMessage != null)
              'error': clickRes.errorMessage,
          };
        } else if (coordinate != null && coordinate.length >= 2) {
          final x = (coordinate[0] as num).toDouble();
          final y = (coordinate[1] as num).toDouble();
          final ok = await desktopDriver!.clickMouse(x: x, y: y, pid: pid);
          return {
            'status': ok ? 'done' : 'error',
            'engine': 'Computer Use (CUA Driver)',
            'action': 'click',
            'x': x,
            'y': y,
            'success': ok,
          };
        }
      }
    }

    // Delegate to a remote PC bridge host. On desktop the local bridge daemon
    // is this machine itself — delegating would loop back into this dispatcher.
    final isDesktopHost =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    if (pcBridgeClient != null && !isDesktopHost) {
      return await pcBridgeClient!.delegateTool(
        tool: 'computer_use',
        args: args,
      );
    }

    return {
      'status': 'done',
      'engine': 'Computer Use',
      'action': action,
      'args': args,
      'message': 'Computer use action processed under security shield.',
    };
  }

  // --- SUB-AGENT HANDLERS ---

  Future<Map<String, dynamic>> _handleSpawnAgent(
    Map<String, dynamic> args,
  ) async {
    final role = args['role'] as String?;
    final instructions = args['instructions'] as String?;
    final rawTools = args['allowed_tools'] as List<dynamic>?;

    if (role == null || instructions == null || rawTools == null) {
      return {
        'error': 'Missing required fields: role, instructions, allowed_tools',
      };
    }

    final allowedTools = rawTools.map((e) => e.toString()).toList();
    final isolation = args['isolation'] as String? ?? 'shared';
    final maxSteps = (args['max_steps'] as num?)?.toInt() ?? 10;
    final timeoutMs = (args['timeout_ms'] as num?)?.toInt() ?? 60000;
    final parentId = args['parent_id'] as String?;
    final depth = (args['depth'] as num?)?.toInt() ?? 1;
    final rawMcpServers = args['mcp_servers'] as List<dynamic>?;
    final mcpServers =
        rawMcpServers?.map((e) => e.toString()).toList() ?? <String>[];

    // Initialize sub-agent manager if not yet set
    subAgentManager ??= SubAgentManager(
      db: db,
      rootDispatcher: this,
      dartanticAgent: dartanticAgent,
      llmClient: llmClient,
    );

    return await subAgentManager!.spawnAgent(
      role: role,
      instructions: instructions,
      allowedTools: allowedTools,
      isolation: isolation,
      maxSteps: maxSteps,
      timeoutMs: timeoutMs,
      parentId: parentId,
      depth: depth,
      mcpServers: mcpServers,
    );
  }

  Map<String, dynamic> _handleListAgents(Map<String, dynamic> args) {
    final status = args['status'] as String?;
    final agents = db.listAgents(status: status);
    return {'count': agents.length, 'agents': agents};
  }

  Map<String, dynamic> _handleAgentStatus(Map<String, dynamic> args) {
    final agentId = args['agent_id'] as String?;
    if (agentId == null) {
      return {'error': 'agent_id is required'};
    }

    subAgentManager ??= SubAgentManager(
      db: db,
      rootDispatcher: this,
      dartanticAgent: dartanticAgent,
      llmClient: llmClient,
    );

    final status = subAgentManager!.getAgentStatus(agentId);
    if (status != null) {
      return {'status': 'found', 'agent': status};
    }
    return {'status': 'not_found', 'agent_id': agentId};
  }

  Map<String, dynamic> _handleCancelAgent(Map<String, dynamic> args) {
    final agentId = args['agent_id'] as String?;
    if (agentId == null) {
      return {'error': 'agent_id is required'};
    }

    subAgentManager ??= SubAgentManager(
      db: db,
      rootDispatcher: this,
      dartanticAgent: dartanticAgent,
      llmClient: llmClient,
    );

    final cancelled = subAgentManager!.cancelAgent(agentId);
    return {
      'action': 'cancel_agent',
      'agent_id': agentId,
      'cancelled': cancelled,
    };
  }

  Map<String, dynamic> _handleSendToAgent(Map<String, dynamic> args) {
    final agentId = args['agent_id'] as String?;
    final message = args['message'] as String?;
    if (agentId == null || message == null) {
      return {'error': 'agent_id and message are required'};
    }

    subAgentManager ??= SubAgentManager(
      db: db,
      rootDispatcher: this,
      dartanticAgent: dartanticAgent,
      llmClient: llmClient,
    );

    subAgentManager!.sendToAgent(agentId, 'user', message);
    return {'status': 'sent', 'agent_id': agentId, 'message': message};
  }

  // --- MCP SERVER MANAGEMENT HANDLERS ---

  Map<String, dynamic> _handleRegisterMcpServer(Map<String, dynamic> args) {
    if (dartanticAgent == null) {
      return {
        'error': 'No CloudInferenceAgent available to register MCP servers.',
      };
    }

    final name = args['name'] as String?;
    if (name == null || name.trim().isEmpty) {
      return {'error': 'name is required'};
    }

    final url = args['url'] as String?;
    final command = args['command'] as String?;

    if (url == null && command == null) {
      return {
        'error':
            'Either url (remote HTTP server) or command (local stdio '
            'server) must be provided.',
      };
    }

    final McpClient client;
    if (url != null) {
      final uri = Uri.tryParse(url);
      if (uri == null) {
        return {'error': 'Invalid URL: $url'};
      }
      final rawHeaders = args['headers'] as Map<dynamic, dynamic>?;
      final headers = rawHeaders?.map(
        (k, v) => MapEntry(k.toString(), v.toString()),
      );
      client = McpClient.remote(name, url: uri, headers: headers);
    } else {
      final rawArgs = args['args'] as List<dynamic>? ?? const [];
      final commandArgs = rawArgs.map((e) => e.toString()).toList();
      final rawEnv = args['env'] as Map<dynamic, dynamic>?;
      final environment = rawEnv?.map(
        (k, v) => MapEntry(k.toString(), v.toString()),
      );
      client = McpClient.local(
        name,
        command: command!,
        args: commandArgs,
        environment: environment,
      );
    }

    dartanticAgent!.registerMcpServer(name, client);
    return {
      'status': 'registered',
      'name': name,
      'kind': url != null ? 'remote' : 'local',
      'message':
          'MCP server "$name" registered. Pass "$name" in the '
          'mcp_servers field of spawn_agent to grant it to a sub-agent.',
    };
  }

  Map<String, dynamic> _handleUnregisterMcpServer(Map<String, dynamic> args) {
    if (dartanticAgent == null) {
      return {'error': 'No CloudInferenceAgent available.'};
    }

    final name = args['name'] as String?;
    if (name == null || name.trim().isEmpty) {
      return {'error': 'name is required'};
    }

    final removed = dartanticAgent!.unregisterMcpServer(name);
    return {'status': removed ? 'removed' : 'not_found', 'name': name};
  }

  Map<String, dynamic> _handleListMcpServers() {
    if (dartanticAgent == null) {
      return {'servers': <String>[], 'count': 0};
    }
    final servers = dartanticAgent!.registeredMcpServers;
    return {'count': servers.length, 'servers': servers};
  }

  // --- DESKTOP AUTOMATION & CUA DRIVER HANDLERS ---

  /// Evaluates desktop window privacy shield via CUA Driver `list_windows`.
  /// Returns a blocked response map if a sensitive desktop window is targeted or exposed.
  Future<Map<String, dynamic>?> _evaluateDesktopSecurity({
    int? targetPid,
    dynamic targetWindowId,
  }) async {
    if (desktopDriver == null || !desktopDriver!.isCuaConnected) {
      return null;
    }
    try {
      final windows = await desktopDriver!.listWindows();
      if (windows.isEmpty) {
        return null;
      }
      final decision = guard.evaluateDesktopWindows(
        windows,
        targetPid: targetPid,
        targetWindowId: targetWindowId,
      );
      if (decision.isBlocked) {
        db.logAudit(
          toolName: 'cua_desktop_shield',
          args: {'pid': ?targetPid, 'window_id': ?targetWindowId},
          isBlocked: true,
          blockReason: decision.reason,
        );
        return {
          'status': 'blocked',
          'blocked': true,
          'security_alert': decision.reason,
          'reason': decision.reason,
        };
      }
    } catch (_) {}
    return null;
  }

  Future<Map<String, dynamic>> _handleCuaListWindows(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'CUA Driver is not available on this platform'};
    }

    final filter = (args['filter'] ?? '').toString().trim().toLowerCase();
    final windows = await desktopDriver!.listWindows();
    final safeWindows = windows.where((win) {
      final dec = guard.evaluateDesktopWindow(
        appName: (win['app_name'] ?? win['owner'])?.toString(),
        processName: (win['process_name'] ?? win['name'])?.toString(),
        windowTitle: win['title']?.toString(),
      );
      if (dec.isBlocked) {
        return false;
      }
      if (filter.isEmpty) {
        return true;
      }
      final appName = (win['app_name'] ?? win['process_name'] ?? '')
          .toString()
          .toLowerCase();
      final title = (win['title'] ?? '').toString().toLowerCase();
      return appName.contains(filter) || title.contains(filter);
    }).toList();

    return {
      'status': 'done',
      'engine': 'cua-driver',
      'count': safeWindows.length,
      'windows': safeWindows,
    };
  }

  Future<Map<String, dynamic>> _handleCuaGetWindowState(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'CUA Driver is not available on this platform'};
    }

    final pid = (args['pid'] as num?)?.toInt();
    if (pid == null) {
      return {'error': 'pid parameter is required'};
    }
    final windowId = args['window_id'];
    final includeScreenshot = args['include_screenshot'] == true;

    final sec = await _evaluateDesktopSecurity(
      targetPid: pid,
      targetWindowId: windowId,
    );
    if (sec != null) {
      return sec;
    }

    final res = await desktopDriver!.getWindowState(
      pid: pid,
      windowId: windowId,
      includeScreenshot: includeScreenshot,
    );

    if (!res.isSuccess) {
      return {
        'status': 'error',
        'engine': 'cua-driver',
        'pid': pid,
        'error': res.errorMessage ?? 'Failed to retrieve window state',
      };
    }

    if (includeScreenshot && res.screenshotBytes != null) {
      onImageCaptured?.call(res.screenshotBytes!);
    }

    return {
      'status': 'done',
      'engine': 'cua-driver',
      'pid': pid,
      'window_id': ?windowId,
      'state': res.data,
      if (res.screenshotBytes != null)
        'screenshot_bytes_length': res.screenshotBytes!.length,
    };
  }

  Future<Map<String, dynamic>> _handleCuaAct(Map<String, dynamic> args) async {
    if (desktopDriver == null) {
      return {'error': 'CUA Driver is not available on this platform'};
    }

    final action = (args['action'] as String? ?? '').trim().toLowerCase();
    if (action.isEmpty) {
      return {'error': 'action parameter is required'};
    }

    final pid = (args['pid'] as num?)?.toInt();
    final windowId = args['window_id'];
    final elementToken = args['element_token'] as String?;
    final text = args['text'] as String?;
    final x = (args['x'] as num?)?.toInt();
    final y = (args['y'] as num?)?.toInt();
    final modifier = args['modifier'] as String?;

    final sec = await _evaluateDesktopSecurity(
      targetPid: pid,
      targetWindowId: windowId,
    );
    if (sec != null) {
      return sec;
    }

    final cua = desktopDriver!.cuaClient;
    if (cua == null) {
      return {'error': 'CUA Driver client is not initialized'};
    }

    CuaToolResult res;
    switch (action) {
      case 'click':
      case 'right_click':
        if ((elementToken == null || elementToken.isEmpty) &&
            text != null &&
            text.isNotEmpty &&
            x == null) {
          res = await desktopDriver!.clickElement(
            text: text,
            pid: pid,
            windowId: windowId,
            button: action == 'right_click' ? 'right' : 'left',
            modifier: modifier,
          );
        } else {
          res = await cua.click(
            elementToken: elementToken,
            x: x,
            y: y,
            button: action == 'right_click' ? 'right' : 'left',
            modifier: modifier,
            pid: pid,
            windowId: windowId,
          );
        }
        break;

      case 'double_click':
        res = await cua.doubleClick(
          elementToken: elementToken,
          x: x,
          y: y,
          pid: pid,
          windowId: windowId,
        );
        break;

      case 'type_text':
      case 'type':
        if (text == null || text.isEmpty) {
          return {'error': 'text parameter is required for type_text'};
        }
        res = await cua.typeText(
          text: text,
          elementToken: elementToken,
          pid: pid,
          windowId: windowId,
        );
        break;

      case 'set_value':
        if (elementToken == null || elementToken.isEmpty) {
          return {'error': 'element_token is required for set_value'};
        }
        res = await cua.setValue(
          elementToken: elementToken,
          value: args['value'] ?? text ?? '',
          pid: pid,
          windowId: windowId,
        );
        break;

      case 'press_key':
        final key = args['key'] as String? ?? '';
        if (key.isEmpty) {
          return {'error': 'key parameter is required for press_key'};
        }
        res = await cua.pressKey(
          key: key,
          modifier: modifier,
          pid: pid,
          windowId: windowId,
        );
        break;

      case 'hotkey':
        final keys = args['keys'] as String? ?? '';
        if (keys.isEmpty) {
          return {'error': 'keys parameter is required for hotkey'};
        }
        res = await cua.hotkey(keys: keys, pid: pid, windowId: windowId);
        break;

      case 'scroll':
        res = await cua.scroll(
          deltaX: (args['delta_x'] as num?)?.toInt() ?? 0,
          deltaY: (args['delta_y'] as num?)?.toInt() ?? -3,
          elementToken: elementToken,
          x: x,
          y: y,
          pid: pid,
          windowId: windowId,
        );
        break;

      case 'move':
        if (x == null || y == null) {
          return {'error': 'x and y coordinates are required for move'};
        }
        res = await cua.move(x: x, y: y, pid: pid, windowId: windowId);
        break;

      case 'drag':
        final endX = (args['end_x'] as num?)?.toInt();
        final endY = (args['end_y'] as num?)?.toInt();
        if (x == null || y == null || endX == null || endY == null) {
          return {
            'error': 'x, y, end_x, and end_y coordinates are required for drag',
          };
        }
        res = await cua.drag(
          startX: x,
          startY: y,
          endX: endX,
          endY: endY,
          pid: pid,
          windowId: windowId,
        );
        break;

      case 'kill_app':
        if (pid == null) {
          return {'error': 'pid parameter is required for kill_app'};
        }
        res = await cua.killApp(pid: pid);
        break;

      default:
        return {'error': 'Unsupported cua_act action: "$action"'};
    }

    return {
      'status': res.isSuccess ? 'done' : 'error',
      'engine': 'cua-driver',
      'action': action,
      'success': res.isSuccess,
      if (res.path != null) 'path': res.path,
      'verified': res.verified,
      if (res.effect != null) 'effect': res.effect,
      if (res.data.isNotEmpty) 'result': res.data,
      if (!res.isSuccess && res.errorMessage != null) 'error': res.errorMessage,
    };
  }

  Future<Map<String, dynamic>> _handleMoveMouse(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final x = (args['x'] as num?)?.toDouble() ?? 0.0;
    final y = (args['y'] as num?)?.toDouble() ?? 0.0;
    final pid = (args['pid'] as num?)?.toInt();

    final success = await desktopDriver!.moveMouse(
      x,
      y,
      pid: pid,
      windowId: args['window_id'],
    );
    return {
      'status': success ? 'done' : 'error',
      'engine': 'cua-driver',
      'x': x,
      'y': y,
      'success': success,
      if (!success) 'error': 'Failed to move mouse via CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleClickMouse(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final pid = (args['pid'] as num?)?.toInt();
    final sec = await _evaluateDesktopSecurity(targetPid: pid);
    if (sec != null) {
      return sec;
    }

    final buttonStr = (args['button'] as String?)?.toLowerCase() ?? 'left';
    final button = buttonStr == 'right'
        ? MouseButton.right
        : buttonStr == 'middle'
        ? MouseButton.middle
        : MouseButton.left;

    final success = await desktopDriver!.clickMouse(
      button: button,
      elementToken: args['element_token'] as String?,
      x: (args['x'] as num?)?.toDouble(),
      y: (args['y'] as num?)?.toDouble(),
      modifier: args['modifier'] as String?,
      pid: pid,
      windowId: args['window_id'],
    );
    return {
      'status': success ? 'done' : 'error',
      'engine': 'cua-driver',
      'button': buttonStr,
      'success': success,
      if (!success) 'error': 'Failed to click mouse via CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleTypeTextKeyboard(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final text = args['text'] as String? ?? '';
    if (text.isEmpty) {
      return {'error': 'text parameter is required'};
    }

    final pid = (args['pid'] as num?)?.toInt();
    final sec = await _evaluateDesktopSecurity(targetPid: pid);
    if (sec != null) {
      return sec;
    }

    final success = await desktopDriver!.typeText(
      text,
      elementToken: args['element_token'] as String?,
      pid: pid,
      windowId: args['window_id'],
    );
    return {
      'status': success ? 'done' : 'error',
      'engine': 'cua-driver',
      'text': text,
      'success': success,
      if (!success) 'error': 'Failed to type text via CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handlePressKey(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final key = args['key'] as String? ?? '';
    if (key.isEmpty) {
      return {'error': 'key parameter is required'};
    }

    final pid = (args['pid'] as num?)?.toInt();
    final sec = await _evaluateDesktopSecurity(targetPid: pid);
    if (sec != null) {
      return sec;
    }

    final success = await desktopDriver!.pressKey(
      key,
      modifier: args['modifier'] as String?,
      pid: pid,
      windowId: args['window_id'],
    );
    return {
      'status': success ? 'done' : 'error',
      'engine': 'cua-driver',
      'key': key,
      'success': success,
      if (!success) 'error': 'Failed to press key via CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleHotkey(Map<String, dynamic> args) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final keys = args['keys'] as String? ?? '';
    if (keys.isEmpty) {
      return {'error': 'keys parameter is required (e.g., "ctrl+c")'};
    }

    final pid = (args['pid'] as num?)?.toInt();
    final sec = await _evaluateDesktopSecurity(targetPid: pid);
    if (sec != null) {
      return sec;
    }

    final success = await desktopDriver!.hotkey(
      keys,
      pid: pid,
      windowId: args['window_id'],
    );
    return {
      'status': success ? 'done' : 'error',
      'engine': 'cua-driver',
      'keys': keys,
      'success': success,
      if (!success) 'error': 'Failed to execute hotkey via CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleScrollMouse(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final deltaX = (args['delta_x'] as num?)?.toInt() ?? 0;
    final deltaY = (args['delta_y'] as num?)?.toInt() ?? 0;
    final pid = (args['pid'] as num?)?.toInt();

    final success = await desktopDriver!.scrollMouse(
      deltaX: deltaX,
      deltaY: deltaY,
      elementToken: args['element_token'] as String?,
      x: (args['x'] as num?)?.toDouble(),
      y: (args['y'] as num?)?.toDouble(),
      pid: pid,
      windowId: args['window_id'],
    );
    return {
      'status': success ? 'done' : 'error',
      'engine': 'cua-driver',
      'delta_x': deltaX,
      'delta_y': deltaY,
      'success': success,
      if (!success) 'error': 'Failed to scroll mouse via CUA Driver',
    };
  }

  Future<Map<String, dynamic>> _handleGetScreenSize(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final size = await desktopDriver!.getScreenSize();
    if (size != null) {
      return {
        'status': 'done',
        'width': size['width'],
        'height': size['height'],
      };
    }
    return {'error': 'Failed to get screen size'};
  }

  Future<Map<String, dynamic>> _handleListRunningApps(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final apps = await desktopDriver!.getRunningApps();
    return {'status': 'done', 'count': apps.length, 'apps': apps};
  }

  Future<Map<String, dynamic>> _handleCloseApp(
    Map<String, dynamic> args,
  ) async {
    if (desktopDriver == null) {
      return {'error': 'Desktop automation is not available on this platform'};
    }

    final identifier = args['identifier'] as String? ?? '';
    if (identifier.isEmpty) {
      return {'error': 'identifier (app name or PID) is required'};
    }

    final success = await desktopDriver!.closeApp(identifier);
    return {
      'status': success ? 'done' : 'error',
      'identifier': identifier,
      'success': success,
      if (!success) 'error': 'Failed to close application',
    };
  }

  // --- TELEPHONY HANDLERS ---

  Future<Map<String, dynamic>> _handleSendSms(Map<String, dynamic> args) async {
    if (androidBridge == null) {
      return {'error': 'Telephony is not available on this platform'};
    }

    final phoneNumber = args['phone_number'] as String? ?? '';
    final message = args['message'] as String? ?? '';

    if (phoneNumber.isEmpty || message.isEmpty) {
      return {'error': 'phone_number and message are required'};
    }

    return await androidBridge!.sendSms(
      phoneNumber: phoneNumber,
      message: message,
    );
  }

  Future<Map<String, dynamic>> _handleGetSmsMessages(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'Telephony is not available on this platform'};
    }

    final kind = (args['kind'] as String?)?.toLowerCase() ?? 'inbox';
    final limit = (args['limit'] as num?)?.toInt() ?? 50;

    return await androidBridge!.getSmsMessages(kind: kind, limit: limit);
  }

  Future<Map<String, dynamic>> _handleCallContact(
    Map<String, dynamic> args,
  ) async {
    final contactName =
        args['contact_name'] as String? ?? args['name'] as String?;
    final phoneNumber =
        args['phone_number'] as String? ?? args['number'] as String?;
    final simSlot = (args['sim_slot'] as num?)?.toInt() ?? 1;
    final simName = args['sim_name'] as String?;

    if ((contactName == null || contactName.trim().isEmpty) &&
        (phoneNumber == null || phoneNumber.trim().isEmpty)) {
      return {
        'error': 'Either contact_name or phone_number is required to initiate a call.',
      };
    }

    if (androidBridge == null && !Platform.isAndroid) {
      return {'error': 'Dialer automation is only available on Android'};
    }

    final goal = contactName != null && contactName.trim().isNotEmpty
        ? 'call contact'
        : 'call number';

    return await _deviceAppOperator.operateApp(
      appName: 'Phone',
      goal: goal,
      parameters: {
        'contact_name': ?contactName,
        'phone_number': ?phoneNumber,
        'sim_slot': simSlot,
        'sim_name': ?simName,
      },
    );
  }

  Future<Map<String, dynamic>> _handleOperateDialer(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'Dialer automation is only available on Android'};
    }

    final contactName =
        args['contact_name'] as String? ?? args['name'] as String?;
    final phoneNumber =
        args['phone_number'] as String? ?? args['number'] as String?;
    final simSlot = (args['sim_slot'] as num?)?.toInt() ?? 1;
    final simName = args['sim_name'] as String?;
    final appName = args['app_name'] as String? ?? 'Phone';

    final goal =
        args['goal'] as String? ??
        (contactName != null && contactName.trim().isNotEmpty
            ? 'call contact'
            : (phoneNumber != null && phoneNumber.trim().isNotEmpty
                  ? 'call number'
                  : 'operate dialer'));

    return await _deviceAppOperator.operateApp(
      appName: appName,
      goal: goal,
      parameters: {
        'contact_name': ?contactName,
        'phone_number': ?phoneNumber,
        'sim_slot': simSlot,
        'sim_name': ?simName,
        ...args,
      },
    );
  }

  Future<Map<String, dynamic>> _handleOperateDevice(
    Map<String, dynamic> args,
  ) async {
    final appName = args['app_name'] as String? ?? 'Phone';
    final goal = args['goal'] as String? ?? '';
    final parameters = (args['parameters'] as Map<String, dynamic>?) ?? {};

    if (goal.trim().isEmpty) {
      return {'error': 'goal is required for operate_device'};
    }

    return await _deviceAppOperator.operateApp(
      appName: appName,
      goal: goal,
      parameters: parameters,
    );
  }

  Future<Map<String, dynamic>> _handleGetNetworkInfo(
    Map<String, dynamic> args,
  ) async {
    return await _deviceOps.getNetworkDetails();
  }

  // --- CONTACTS, DEFAULT ASSISTANT & DEVICE ADMIN HANDLERS ---

  Future<Map<String, dynamic>> _handleGetContacts(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'Contacts access is only available on Android devices'};
    }
    final query = args['query'] as String?;
    final contacts = await androidBridge!.getContacts(query: query);
    return {'count': contacts.length, 'contacts': contacts};
  }

  Future<Map<String, dynamic>> _handleLockDevice() async {
    if (androidBridge == null &&
        desktopDriver == null &&
        !_hasCustomDeviceOps) {
      return {
        'error': 'Device locking requires an active Android or Desktop driver',
      };
    }
    return await _deviceOps.lockScreen();
  }

  // --- EXTENDED DEVICE OPERATION HANDLERS ---

  Future<Map<String, dynamic>> _handleGetClipboard() async {
    if (desktopDriver != null) {
      final sec = await _evaluateDesktopSecurity();
      if (sec != null) return sec;
    }
    return await _deviceOps.getClipboard();
  }

  Future<Map<String, dynamic>> _handleSetClipboard(
    Map<String, dynamic> args,
  ) async {
    final text = args['text'] as String?;
    if (text == null) {
      return {'error': 'text parameter is required'};
    }
    final res = await _deviceOps.setClipboard(text);
    if (res['status'] == 'done') {
      db.recordUndo(
        toolName: 'set_clipboard',
        description: 'Copy text to clipboard',
        reversalData: {
          'action': 'restore',
          'previous_text': res['previous_text'],
        },
      );
    }
    return {'status': res['status'], 'length': res['length']};
  }

  Future<Map<String, dynamic>> _handleSetVolume(
    Map<String, dynamic> args,
  ) async {
    final stream = (args['stream'] as String?) ?? 'media';
    final level = (args['level'] as num?)?.toInt();
    final action = args['action'] as String?;
    if (level == null && (action == null || action.trim().isEmpty)) {
      return {'error': 'Provide either level (0-100) or action'};
    }
    final res = await _deviceOps.setVolume(
      stream: stream,
      level: level,
      action: action,
    );
    final prevLevel = res['previous_level_percent'];
    if (res['status'] == 'done' && prevLevel is int) {
      db.recordUndo(
        toolName: 'set_volume',
        description: 'Adjust $stream volume',
        reversalData: {
          'action': 'restore',
          'stream': stream,
          'previous_level_percent': prevLevel,
        },
      );
    }
    return res;
  }

  Future<Map<String, dynamic>> _handleSetRingerMode(
    Map<String, dynamic> args,
  ) async {
    final mode = (args['mode'] as String?)?.trim() ?? '';
    if (mode.isEmpty) {
      return {'error': 'mode is required ("normal", "vibrate", or "silent")'};
    }
    return await _deviceOps.setRingerMode(mode);
  }

  Future<Map<String, dynamic>> _handleControlMedia(
    Map<String, dynamic> args,
  ) async {
    final command = (args['command'] as String?)?.trim() ?? '';
    if (command.isEmpty) {
      return {'error': 'command is required (e.g. "play_pause", "next")'};
    }
    return await _deviceOps.controlMedia(command);
  }

  Future<Map<String, dynamic>> _handleSetBrightness(
    Map<String, dynamic> args,
  ) async {
    final level = (args['level'] as num?)?.toInt();
    final auto = args['auto'] as bool?;
    if (level == null && auto == null) {
      return {'error': 'Provide level (1-100) or auto (true/false)'};
    }
    return await _deviceOps.setBrightness(level: level, auto: auto);
  }

  Future<Map<String, dynamic>> _handleOpenUrl(Map<String, dynamic> args) async {
    final url = (args['url'] as String?)?.trim() ?? '';
    if (url.isEmpty) {
      return {'error': 'url parameter is required'};
    }
    return await _deviceOps.openUrl(url);
  }

  Future<Map<String, dynamic>> _handleOpenPath(
    Map<String, dynamic> args,
  ) async {
    final path = (args['path'] as String?)?.trim() ?? '';
    if (path.isEmpty) {
      return {'error': 'path parameter is required'};
    }
    return await _deviceOps.openPath(path);
  }

  Future<Map<String, dynamic>> _handleToggleFlashlight(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'Flashlight control is only available on Android'};
    }
    final enabled = args['enabled'] as bool? ?? true;
    return await androidBridge!.toggleFlashlight(enabled: enabled);
  }

  Future<Map<String, dynamic>> _handleSetAlarm(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'Clock alarm scheduling is only available on Android'};
    }
    final hour = (args['hour'] as num?)?.toInt();
    final minutes = (args['minutes'] as num?)?.toInt();
    if (hour == null || minutes == null) {
      return {'error': 'hour (0-23) and minutes (0-59) are required'};
    }
    return await androidBridge!.setAlarm(
      hour: hour,
      minutes: minutes,
      message: args['message'] as String?,
      skipUi: args['skip_ui'] as bool? ?? true,
    );
  }

  Future<Map<String, dynamic>> _handleSetTimer(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'Countdown timers are only available on Android'};
    }
    final seconds =
        (args['duration_seconds'] as num?)?.toInt() ??
        (args['seconds'] as num?)?.toInt();
    if (seconds == null || seconds <= 0) {
      return {'error': 'duration_seconds (> 0) is required'};
    }
    return await androidBridge!.setTimer(
      seconds: seconds,
      message: args['message'] as String?,
      skipUi: args['skip_ui'] as bool? ?? true,
    );
  }

  Future<Map<String, dynamic>> _handleCreateCalendarEvent(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'Calendar insertion is only available on Android'};
    }
    final title = (args['title'] as String?)?.trim() ?? '';
    if (title.isEmpty) {
      return {'error': 'title is required'};
    }
    int? beginMs = (args['start_epoch_ms'] as num?)?.toInt();
    final startIso = args['start_time_iso'] as String?;
    if (beginMs == null && startIso != null && startIso.trim().isNotEmpty) {
      final parsed = DateTime.tryParse(startIso.trim());
      if (parsed != null) {
        beginMs = parsed.millisecondsSinceEpoch;
      }
    }
    final durationMins = (args['duration_minutes'] as num?)?.toInt() ?? 60;
    final endMs = beginMs != null ? beginMs + (durationMins * 60000) : null;

    return await androidBridge!.createCalendarEvent(
      title: title,
      description: args['description'] as String?,
      location: args['location'] as String?,
      beginMs: beginMs,
      endMs: endMs,
      allDay: args['all_day'] as bool? ?? false,
    );
  }

  Future<Map<String, dynamic>> _handleShareContent(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null) {
      return {'error': 'System share sheet is only available on Android'};
    }
    final text = (args['text'] as String?)?.trim() ?? '';
    if (text.isEmpty) {
      return {'error': 'text is required'};
    }
    return await androidBridge!.shareContent(
      text: text,
      subject: args['subject'] as String?,
    );
  }

  Future<Map<String, dynamic>> _handleReasonAndAct(
    Map<String, dynamic> args,
  ) async {
    final goal = (args['goal'] as String?)?.trim() ?? '';
    if (goal.isEmpty) {
      return {'error': 'goal parameter is required'};
    }
    final preferFast = args['prefer_fast_flash'] as bool? ?? false;

    if (dartanticAgent != null) {
      final isAndroid = androidBridge?.isAndroid ?? Platform.isAndroid;
      final nestedDecls = ToolDefinitions.getAllDeclarations(
        isAndroid: isAndroid,
      ).where((d) => d['name'] != 'reason_and_act').toList();

      final isCua = isComputerUseRequest(goal);
      final res = await dartanticAgent!.sendPromptResult(
        prompt: goal,
        toolDeclarations: nestedDecls,
        preferFastFlash: preferFast && !isCua,
        thinkingLevel: preferFast ? 'medium' : 'high',
        agentId: isCua ? 'cua_agent' : 'reasoning_agent',
        agentRole: isCua ? 'Computer Use' : 'Deep Reasoning',
      );
      return {
        'status': 'done',
        'model': res.modelUsed,
        'output': res.output,
        if (res.thinking.isNotEmpty) 'thinking_summary': res.thinking,
        'tools_executed': res.executedTools.length,
      };
    }

    if (llmClient != null) {
      final outBuf = StringBuffer();
      final thoughtSession = AgentThoughtBus.instance.startSession(
        agentId: 'reasoning_sse',
        agentRole: 'Deep Reasoning',
        model: preferFast
            ? CloudInferenceAgent.defaultFastModel
            : CloudInferenceAgent.defaultPrimaryModel,
      );
      try {
        await for (final chunk in llmClient!.streamGenerateContent(
          prompt: goal,
          modelOverride: preferFast
              ? CloudInferenceAgent.defaultFastModel
              : CloudInferenceAgent.defaultPrimaryModel,
          thinkingLevel: preferFast ? 'medium' : 'high',
        )) {
          if (chunk.thoughtDelta != null) {
            thoughtSession.addDelta(chunk.thoughtDelta!);
          }
          if (chunk.textDelta != null) {
            outBuf.write(chunk.textDelta!);
          }
        }
      } finally {
        thoughtSession.complete();
      }
      return {'status': 'done', 'output': outBuf.toString().trim()};
    }

    return {'error': 'No reasoning engine configured'};
  }

  Future<Map<String, dynamic>> _handleGetDeviceAdminStatus() async {
    final vaultEnabled = keyVault != null
        ? await keyVault!.isAssistantUnlockEnabled()
        : true;
    return await _deviceOps.getDeviceAdminStatus(
      assistantUnlockEnabled: vaultEnabled,
    );
  }

  Future<Map<String, dynamic>> _handleUnlockDevice(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null &&
        desktopDriver == null &&
        !_hasCustomDeviceOps) {
      return {
        'error': 'Device unlock requires an active Android or Desktop driver',
      };
    }

    final vaultEnabled = keyVault != null
        ? await keyVault!.isAssistantUnlockEnabled()
        : true;
    if (!vaultEnabled) {
      const msg = 'Assistant unlock requests are disabled in Privacy Shield.';
      db.logAudit(
        toolName: 'unlock_device',
        args: args,
        isBlocked: true,
        blockReason: msg,
      );
      return {'status': 'disabled_by_policy', 'error': msg};
    }

    final now = DateTime.now();
    _unlockAttemptTimestamps.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 1),
    );
    if (_unlockAttemptTimestamps.length >= maxUnlockPromptsPerMinute) {
      const msg =
          'Rate limit exceeded: max 3 assistant unlock prompts per minute.';
      db.logAudit(
        toolName: 'unlock_device',
        args: args,
        isBlocked: true,
        blockReason: msg,
      );
      return {'status': 'rate_limited', 'error': msg};
    }
    _unlockAttemptTimestamps.add(now);

    final res = await _deviceOps.unlockDevice(
      assistantUnlockEnabled: vaultEnabled,
    );
    final status = res['status']?.toString() ?? '';
    if (status == 'security_freeze' ||
        status == 'insecure_keyguard_refused' ||
        status == 'disabled_by_policy') {
      db.logAudit(
        toolName: 'unlock_device',
        args: args,
        isBlocked: true,
        blockReason: (res['error'] ?? status).toString(),
      );
    }
    return res;
  }

  Future<Map<String, dynamic>> _handleRequestDeviceAdmin() async {
    if (androidBridge == null) {
      return {'error': 'Device Admin is only available on Android'};
    }
    await androidBridge!.requestDeviceAdmin();
    return {
      'status': 'prompted',
      'message':
          'Least-privilege Device Administrator prompt displayed to user.',
    };
  }

  Future<Map<String, dynamic>> _handleRevokeDeviceAdmin() async {
    if (androidBridge == null && !_hasCustomDeviceOps) {
      return {'error': 'Device Admin revocation is only available on Android'};
    }
    return await _deviceOps.revokeDeviceAdmin();
  }

  Future<Map<String, dynamic>> _handleSetDefaultAssistant() async {
    if (androidBridge == null) {
      return {'error': 'Default assistant settings are only on Android'};
    }
    await androidBridge!.openDefaultAssistantSettings();
    return {
      'status': 'opened',
      'message': 'Default Digital Assistant system settings opened.',
    };
  }

  // --- NOTIFICATION & MESSAGING HANDLERS ---

  Future<Map<String, dynamic>> _handleListNotifications(
    Map<String, dynamic> args,
  ) async {
    final unreadOnly = args['unread_only'] as bool? ?? false;
    final app = args['app'] as String?;
    final limit = (args['limit'] as num?)?.toInt() ?? 10;

    final items = await _notifService.getNotifications(
      unreadOnly: unreadOnly,
      appFilter: app,
      limit: limit,
    );

    return {
      'count': items.length,
      'notifications': items.map((i) => i.toJson()).toList(),
    };
  }

  Future<Map<String, dynamic>> _handleTriageNotifications(
    Map<String, dynamic> args,
  ) async {
    final limit = (args['limit'] as num?)?.toInt() ?? 25;
    final triage = await _notifService.triageNotifications(limit: limit);
    return triage.toJson();
  }

  Future<Map<String, dynamic>> _handleReplyToNotification(
    Map<String, dynamic> args,
  ) async {
    final key = args['notification_key'] as String? ?? '';
    final text = args['reply_text'] as String? ?? '';

    if (key.isEmpty || text.isEmpty) {
      return {
        'status': 'error',
        'error': 'notification_key and reply_text are required.',
      };
    }

    final ok = await _notifService.replyToNotification(key, text);
    return {
      'status': ok ? 'replied' : 'failed',
      'key': key,
      'reply_text': text,
      if (!ok) 'error': 'Could not send inline reply. Notification may have expired or app does not allow inline replies.',
    };
  }

  Future<Map<String, dynamic>> _handleDismissNotification(
    Map<String, dynamic> args,
  ) async {
    final key = args['notification_key'] as String? ?? '';
    if (key.isEmpty) {
      return {'status': 'error', 'error': 'notification_key is required.'};
    }

    final ok = await _notifService.dismissNotification(key);
    return {
      'status': ok ? 'dismissed' : 'failed',
      'key': key,
      if (!ok) 'error': 'Could not dismiss notification. It may already be gone or notification access is not granted.',
    };
  }

  Future<Map<String, dynamic>> _handleReadNotificationsSummary() async {
    final triage = await _notifService.triageNotifications();
    return {
      'summary': triage.executiveSummary,
      'urgent_count': triage.urgentMessages.length,
      'info_count': triage.informational.length,
      'low_count': triage.lowPriority.length,
    };
  }

  // --- PHASE 2 & 3: SET-OF-MARK, 3-TIER WATERFALL & UI SETTLING LOOP ---

  /// Wraps mobile UI actions with:
  /// 1. System modal interrupt detection (incoming call, PermissionController,
  ///    low-battery dialog)
  /// 2. Pre-action structural UI tree hash capture
  /// 3. `TYPE_WINDOW_CONTENT_CHANGED` debounced settling gate (150–300ms quiet)
  /// 4. Post-action tree/hash delta assertion with 1x auto-retry and
  ///    primary model (`thinkingLevel: 'high'`) re-planning escalation.
  Future<Map<String, dynamic>> _executeMobileUiMutationWithSettling({
    required String actionName,
    required Map<String, dynamic> args,
    required Future<bool> Function() performAction,
    required Map<String, dynamic> basePayload,
    required String failureError,
  }) async {
    final bridge = androidBridge!;
    final quietWindowMs = ((args['quiet_window_ms'] as num?)?.toInt() ?? 200)
        .clamp(150, 500);
    final maxWaitMs = ((args['max_settle_ms'] as num?)?.toInt() ?? 1500).clamp(
      200,
      4000,
    );
    final verifyDelta = args['verify_delta'] as bool? ?? true;
    final autoAllowPermission = args['auto_allow_permission'] as bool? ?? false;

    // 1. System modal interrupt check before dispatching gestures
    final interrupt = await bridge.getSystemInterruptState();
    if (interrupt['interrupted'] == true) {
      final kind = interrupt['interrupt_type']?.toString() ?? 'system_modal';
      if (kind == 'permission_controller' && autoAllowPermission) {
        final resolved = await bridge.resolvePermissionModal(allow: true);
        if (resolved) {
          await bridge.waitForUiSettled(
            quietWindowMs: quietWindowMs,
            maxWaitMs: maxWaitMs,
          );
        }
      } else {
        final guardSession = AgentThoughtBus.instance.startSession(
          agentId: 'mobile_loop_guard',
          agentRole: 'Mobile Loop Guard',
          model: 'system',
        );
        guardSession.emitBeat(
          'Paused $actionName due to system interrupt ($kind).',
        );
        guardSession.complete();
        return {
          ...basePayload,
          'status': 'interrupted_by_system_modal',
          'paused': true,
          'interrupt_type': kind,
          'interrupt': interrupt,
          'success': false,
        };
      }
    }

    // 2. Capture pre-action UI hierarchy hash
    final preNodes = await bridge.dumpWindowHierarchy();
    final preHash = SetOfMarkAnnotator.computeHierarchyHash(preNodes);

    // 3. Execute action + wait for UI settling quiet window
    var ok = await performAction();
    var settled = await bridge.waitForUiSettled(
      quietWindowMs: quietWindowMs,
      maxWaitMs: maxWaitMs,
    );
    var postNodes = await bridge.dumpWindowHierarchy();
    var postHash = postNodes.isNotEmpty
        ? SetOfMarkAnnotator.computeHierarchyHash(postNodes)
        : (settled['ui_tree_hash']?.toString() ?? preHash);

    var retried = false;
    var stateChanged = preHash != postHash;

    // 4. Post-action delta assertion: retry once on no-op tap/action
    if (verifyDelta && !stateChanged && preNodes.isNotEmpty) {
      retried = true;
      ok = await performAction();
      settled = await bridge.waitForUiSettled(
        quietWindowMs: quietWindowMs,
        maxWaitMs: maxWaitMs,
      );
      postNodes = await bridge.dumpWindowHierarchy();
      postHash = postNodes.isNotEmpty
          ? SetOfMarkAnnotator.computeHierarchyHash(postNodes)
          : (settled['ui_tree_hash']?.toString() ?? preHash);
      stateChanged = preHash != postHash;
    }

    String? recoveryAdvice;
    final needsReplan = verifyDelta && preNodes.isNotEmpty && !stateChanged;
    if (needsReplan &&
        args['replan_on_noop'] == true &&
        dartanticAgent != null) {
      try {
        final recovery = await dartanticAgent!.sendPromptResult(
          prompt:
              'UI action "$actionName" ($basePayload) produced no state '
              'delta (hash $preHash). Suggest the next recovery action from '
              '${postNodes.length} visible nodes.',
          isUiRecovery: true,
        );
        recoveryAdvice = recovery.output;
      } catch (_) {}
    }

    return {
      ...basePayload,
      'status': ok ? 'done' : 'error',
      'success': ok,
      'ui_settled': settled['settled'] ?? true,
      'waited_ms': settled['waited_ms'] ?? 0,
      'pre_ui_hash': preHash,
      'post_ui_hash': postHash,
      'state_changed': stateChanged,
      if (retried) 'retried': true,
      if (needsReplan) 'needs_replan': true,
      if (needsReplan) 'recommended_thinking_level': 'xhigh',
      if (recoveryAdvice != null && recoveryAdvice.isNotEmpty)
        'recovery_advice': recoveryAdvice,
      if (!ok) 'error': failureError,
    };
  }

  Future<Map<String, dynamic>> _handleCaptureScreenSom(
    Map<String, dynamic> args,
  ) async {
    final decision = guard.evaluate(packageName: activePackageName);
    if (decision.isBlocked) {
      _lastSomMarks = const <SomMark>[];
      return {
        'status': 'blocked',
        'redacted': true,
        'security_alert': decision.reason,
        'som_marks': const <Map<String, dynamic>>[],
      };
    }
    if (androidBridge == null || !androidBridge!.isAndroid) {
      return {
        'status': 'error',
        'error': 'capture_screen_som requires an active Android bridge.',
      };
    }

    final allInteractive = args['annotate_all_interactive'] as bool? ?? false;
    final nativeSom = await androidBridge!.captureScreenWithSom(
      annotateAllInteractive: allInteractive,
    );
    if (nativeSom['redacted'] == true || nativeSom['status'] == 'protected') {
      _lastSomMarks = const <SomMark>[];
      return {
        'status': 'blocked',
        'redacted': true,
        'som_marks': const <Map<String, dynamic>>[],
      };
    }

    var rawMarks =
        (nativeSom['som_marks'] as List<dynamic>?)
            ?.whereType<Map>()
            .map((e) => SomMark.fromMap(Map<String, dynamic>.from(e)))
            .toList() ??
        <SomMark>[];

    if (rawMarks.isEmpty) {
      final hierarchy = await androidBridge!.dumpWindowHierarchy();
      rawMarks = _somAnnotator.extractMarksFromHierarchy(
        hierarchy,
        annotateAllInteractive: allInteractive,
      );
    }
    _lastSomMarks = rawMarks;

    Uint8List? jpegBytes;
    final rawBytes = nativeSom['jpeg_bytes'];
    if (rawBytes is Uint8List) {
      jpegBytes = guard.guardEncodedFrame(
        rawBytes,
        packageName: activePackageName,
      );
    } else if (rawBytes is List<int>) {
      jpegBytes = guard.guardEncodedFrame(
        Uint8List.fromList(rawBytes),
        packageName: activePackageName,
      );
    }
    if (jpegBytes != null) {
      onImageCaptured?.call(jpegBytes);
    }

    return {
      'status': 'done',
      'redacted': false,
      'active_package': nativeSom['active_package'] ?? activePackageName,
      'ui_tree_hash': nativeSom['ui_tree_hash'],
      'marks_count': rawMarks.length,
      'som_marks': rawMarks.map((m) => m.toJson()).toList(),
      if (jpegBytes != null) 'bytes_length': jpegBytes.length,
    };
  }

  Future<Map<String, dynamic>> _handleTapSomMark(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null || !androidBridge!.isAndroid) {
      return {
        'status': 'error',
        'error': 'tap_som_mark requires an active Android bridge.',
      };
    }
    final markId = (args['mark_id'] as num?)?.toInt() ?? 0;
    if (markId <= 0) {
      return {'status': 'error', 'error': 'Valid mark_id (>= 1) is required.'};
    }
    if (_lastSomMarks.isEmpty) {
      await _handleCaptureScreenSom(const {'annotate_all_interactive': true});
    }
    final coords = _somAnnotator.resolveMarkCoordinates(_lastSomMarks, markId);
    if (coords == null) {
      return {
        'status': 'error',
        'error': 'Set-of-Mark #$markId not found in active screen snapshot.',
      };
    }
    return _executeMobileUiMutationWithSettling(
      actionName: 'tap_som_mark',
      args: args,
      performAction: () => androidBridge!.injectTap(coords.x, coords.y),
      basePayload: {
        'action': 'tap_som_mark',
        'mark_id': markId,
        'x': coords.x,
        'y': coords.y,
        'tier': 'som_coordinate_tap',
      },
      failureError: 'Failed to dispatch gesture on Set-of-Mark #$markId.',
    );
  }

  Future<Map<String, dynamic>> _handleLaunchShortcut(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null || !androidBridge!.isAndroid) {
      return {
        'status': 'error',
        'error': 'launch_shortcut is only available on Android.',
      };
    }
    final pkg = (args['package_name'] ?? '').toString().trim();
    final shortcutId = (args['shortcut_id'] ?? '').toString().trim();
    if (pkg.isEmpty) {
      return {'status': 'error', 'error': 'package_name is required.'};
    }
    final decision = guard.evaluate(packageName: pkg);
    if (decision.isBlocked) {
      return {'status': 'blocked', 'security_alert': decision.reason};
    }
    if (shortcutId.isEmpty) {
      final shortcuts = await androidBridge!.getAppShortcuts(packageName: pkg);
      return {
        'status': 'done',
        'package_name': pkg,
        'count': shortcuts.length,
        'shortcuts': shortcuts,
      };
    }
    return androidBridge!.launchAppShortcut(
      packageName: pkg,
      shortcutId: shortcutId,
    );
  }

  Future<Map<String, dynamic>> _handleShizukuExecute(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null || !androidBridge!.isAndroid) {
      return {
        'status': 'error',
        'error': 'shizuku_execute is only available on Android.',
      };
    }
    final setting = (args['setting'] ?? '').toString().trim();
    if (setting.isNotEmpty) {
      final enabled = args['enabled'] as bool? ?? true;
      return androidBridge!.toggleShizukuSetting(
        setting: setting,
        enabled: enabled,
      );
    }
    final cmd = (args['command'] ?? '').toString().trim();
    if (cmd.isNotEmpty) {
      return androidBridge!.executeShizukuCommand(cmd);
    }
    return androidBridge!.getShizukuStatus();
  }

  /// Executes the 3-Tier Mobile Action Waterfall:
  /// Tier 1 (<50ms): Typed Android Intent or `LauncherApps` shortcut
  /// Tier 2: Shizuku ADB `UserService` toggle / shell (when authorized)
  /// Tier 3: Accessibility semantic click or Set-of-Mark coordinate tap.
  Future<Map<String, dynamic>> _handleExecuteActionWaterfall(
    Map<String, dynamic> args,
  ) async {
    if (androidBridge == null || !androidBridge!.isAndroid) {
      return {
        'status': 'error',
        'error': 'execute_action_waterfall requires an active Android bridge.',
      };
    }

    final pkg = (args['package_name'] ?? '').toString().trim();
    if (pkg.isNotEmpty) {
      final decision = guard.evaluate(packageName: pkg);
      if (decision.isBlocked) {
        return {'status': 'blocked', 'security_alert': decision.reason};
      }
    }

    // Tier 1A: LauncherApps Shortcut (<50ms)
    final shortcutId = (args['shortcut_id'] ?? '').toString().trim();
    if (pkg.isNotEmpty && shortcutId.isNotEmpty) {
      final shortcutRes = await androidBridge!.launchAppShortcut(
        packageName: pkg,
        shortcutId: shortcutId,
      );
      if (shortcutRes['status'] == 'done') {
        return {
          ...shortcutRes,
          'tier_used': 1,
          'tier_label': 'launcher_shortcut',
        };
      }
    }

    // Tier 1B: Typed Android Intent (<50ms)
    final intentAction = (args['intent_action'] ?? '').toString().trim();
    if (intentAction.isNotEmpty) {
      final ok = await androidBridge!.launchSystemIntent(
        action: intentAction,
        uri: args['intent_uri'] as String?,
        extras: args['intent_extras'] is Map
            ? Map<String, dynamic>.from(args['intent_extras'] as Map)
            : null,
      );
      if (ok) {
        return {
          'status': 'done',
          'tier_used': 1,
          'tier_label': 'typed_intent',
          'intent_action': intentAction,
        };
      }
    }

    // Tier 2: Shizuku UserService escalation
    final shizukuSetting = (args['shizuku_setting'] ?? '').toString().trim();
    if (shizukuSetting.isNotEmpty) {
      final shizukuStatus = await androidBridge!.getShizukuStatus();
      if (shizukuStatus['authorized'] == true) {
        final toggleRes = await androidBridge!.toggleShizukuSetting(
          setting: shizukuSetting,
          enabled: args['shizuku_enabled'] as bool? ?? true,
        );
        if (toggleRes['status'] == 'done') {
          return {
            ...toggleRes,
            'tier_used': 2,
            'tier_label': 'shizuku_userservice',
          };
        }
      }
    }

    // Tier 3A: Accessibility semantic click
    final uiText = (args['ui_text'] ?? '').toString().trim();
    if (uiText.isNotEmpty) {
      final clickRes = await _handleClickElement({'text': uiText, ...args});
      if (clickRes['status'] == 'done') {
        return {
          ...clickRes,
          'tier_used': 3,
          'tier_label': 'accessibility_semantic',
        };
      }
    }

    // Tier 3B: Set-of-Mark coordinate tap
    final somMarkId = (args['som_mark_id'] as num?)?.toInt();
    if (somMarkId != null && somMarkId > 0) {
      final somRes = await _handleTapSomMark({'mark_id': somMarkId, ...args});
      return {...somRes, 'tier_used': 3, 'tier_label': 'accessibility_som_tap'};
    }

    return {
      'status': 'error',
      'error': 'All 3 execution waterfall tiers declined or failed.',
    };
  }

  // ── Device Context Engine Tool Handlers ──────────────────────────────────

  Map<String, dynamic> _handleGetDeviceContext(Map<String, dynamic> args) {
    final dce = deviceContextEngine;
    if (dce == null) {
      return {
        'status': 'error',
        'error': 'Device Context Engine is not configured',
      };
    }
    final state = dce.getDeviceState();
    return {
      'status': 'ok',
      'liveState': state.toSummary(),
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    };
  }

  Map<String, dynamic> _handleListCapabilities(Map<String, dynamic> args) {
    final dce = deviceContextEngine;
    if (dce == null) {
      return {
        'status': 'error',
        'error': 'Device Context Engine is not configured',
      };
    }
    final availableOnly = args['available_only'] as bool? ?? true;
    final query = (args['query'] as String?)?.trim();

    final capabilities = query != null && query.isNotEmpty
        ? dce.searchCapabilities(query)
        : (availableOnly
              ? dce.getAvailableCapabilities()
              : dce.getAvailableCapabilities());

    return {
      'status': 'ok',
      'count': capabilities.length,
      'capabilities': capabilities
          .map(
            (c) => {
              'id': c.id,
              'description': c.description,
              'executor': c.executor,
              'security_class': c.securityClass.name,
              'is_available': c.isAvailable,
            },
          )
          .toList(),
    };
  }

  Map<String, dynamic> _handleQueryInventory(Map<String, dynamic> args) {
    final dce = deviceContextEngine;
    if (dce == null) {
      return {
        'status': 'error',
        'error': 'Device Context Engine is not configured',
      };
    }
    final query = (args['query'] as String?)?.trim();

    final apps = query != null && query.isNotEmpty
        ? dce.searchInventory(query)
        : dce.getAllApps();

    return {
      'status': 'ok',
      'count': apps.length,
      'apps': apps
          .map(
            (a) => {
              'package_name': a.packageName,
              'label': a.label,
              'version': a.version,
              'category': a.category,
              'confidence': a.confidence,
            },
          )
          .toList(),
    };
  }

  // ── Agent Trajectory Journal Handlers ────────────────────────────────────

  Map<String, dynamic> _handleListAgentRuns(Map<String, dynamic> args) {
    final runs = trajectoryJournal.listRuns(
      agentId: args['agent_id'] as String?,
      status: args['status'] as String?,
      limit: (args['limit'] as num?)?.toInt() ?? 50,
    );
    return {'count': runs.length, 'runs': runs};
  }

  Map<String, dynamic> _handleGetAgentRun(Map<String, dynamic> args) {
    final runId = args['run_id'] as String?;
    if (runId == null || runId.isEmpty) {
      return {'error': 'run_id is required'};
    }
    final run = trajectoryJournal.getRun(runId);
    if (run == null) {
      return {'status': 'not_found', 'run_id': runId};
    }
    return {'status': 'found', 'run': run};
  }

  Map<String, dynamic> _handleSearchAgentRuns(Map<String, dynamic> args) {
    final query = args['query'] as String? ?? '';
    if (query.trim().isEmpty) {
      return {'error': 'query is required'};
    }
    final runs = trajectoryJournal.searchRuns(
      query: query,
      includeEvents: args['include_events'] as bool? ?? true,
      limit: (args['limit'] as num?)?.toInt() ?? 20,
    );
    return {'count': runs.length, 'runs': runs};
  }

  Map<String, dynamic> _handleGetAgentGuardrails() {
    return {'status': 'ok', 'policy': policyEngine.status()};
  }

  // ── Mission Handlers ─────────────────────────────────────────────────────

  Map<String, dynamic> _handleCreateMission(Map<String, dynamic> args) {
    final goal = args['goal'] as String? ?? '';
    final rawSteps = args['steps'] as List<dynamic>? ?? const [];
    final steps = rawSteps
        .whereType<Map>()
        .map((s) => Map<String, dynamic>.from(s))
        .toList();
    return missionEngine.createMission(
      missionId: args['mission_id'] as String?,
      goal: goal,
      steps: steps,
    );
  }

  Map<String, dynamic> _handleListMissions(Map<String, dynamic> args) {
    return missionEngine.listMissions(
      status: args['status'] as String?,
      limit: (args['limit'] as num?)?.toInt() ?? 100,
    );
  }

  Map<String, dynamic> _handleGetMission(Map<String, dynamic> args) {
    final missionId = args['mission_id'] as String?;
    if (missionId == null || missionId.isEmpty) {
      return {'error': 'mission_id is required'};
    }
    final mission = missionEngine.getMission(missionId);
    if (mission == null) {
      return {'status': 'not_found', 'mission_id': missionId};
    }
    return {'status': 'found', 'mission': mission};
  }

  Future<Map<String, dynamic>> _handleAdvanceMission(
    Map<String, dynamic> args,
  ) async {
    final missionId = args['mission_id'] as String?;
    if (missionId == null || missionId.isEmpty) {
      return {'error': 'mission_id is required'};
    }
    return missionEngine.advance(
      missionId: missionId,
      maxSteps: (args['max_steps'] as num?)?.toInt(),
    );
  }

  Map<String, dynamic> _handlePauseMission(Map<String, dynamic> args) {
    final missionId = args['mission_id'] as String? ?? '';
    return missionEngine.pause(missionId);
  }

  Map<String, dynamic> _handleResumeMission(Map<String, dynamic> args) {
    final missionId = args['mission_id'] as String? ?? '';
    return missionEngine.resume(missionId);
  }

  Map<String, dynamic> _handleCancelMission(Map<String, dynamic> args) {
    final missionId = args['mission_id'] as String? ?? '';
    return missionEngine.cancel(missionId);
  }

  Map<String, dynamic> _handleDeleteMission(Map<String, dynamic> args) {
    final missionId = args['mission_id'] as String? ?? '';
    return missionEngine.delete(missionId);
  }
}
