/// Pre-execution policy engine for agent tool calls.
///
/// Sits between [ToolDispatcher]'s argument validation and the tool
/// handlers. Every dispatched tool call is evaluated for:
///
///  * **Catastrophic patterns** — shell commands that can destroy the
///    system or data (fork bombs, root filesystem wipes, disk format,
///    power commands) are hard-blocked regardless of caller.
///  * **Rate limits** — mutating/interactive tools are limited to N calls
///    per minute per tool to bound blast radius from a misbehaving or
///    prompt-injected agent loop.
///  * **Risk classification** — every call is tagged `safe`, `moderate`,
///    `high`, or `critical` for audit and UI surfacing.
///
/// Decisions are enforced inside `ToolDispatcher.dispatch`; blocked calls
/// are written to the audit log like other security-gate rejections.
class AgentPolicyEngine {
  /// Sliding-window rate limits: tool name → max calls per minute.
  /// Tools not listed are unlimited. Tune via [setRateLimit].
  static const Map<String, int> defaultRateLimits = {
    'run_shell_command': 12,
    'shizuku_execute': 12,
    'execute_action_waterfall': 12,
    'cua_act': 30,
    'click_element': 60,
    'click_mouse': 60,
    'touch_gesture': 60,
    'input_text': 30,
    'type_text_keyboard': 30,
    'navigate': 30,
    'open_url': 20,
    'open_application': 20,
    'open_path': 20,
    'close_app': 20,
    'send_sms': 5,
    'call_contact': 5,
    'make_call': 5,
    'operate_dialer': 10,
    'operate_device': 10,
    'operate_device_app': 10,
    'create_calendar_event': 10,
    'share_content': 10,
    'reply_to_notification': 10,
    'dismiss_notification': 20,
    'set_clipboard': 20,
    'delete_workflow': 10,
    'cancel_scheduled_workflow': 10,
    'forget': 20,
    'forget_topic': 10,
    'undo_last': 20,
    'spawn_agent': 10,
    'delegate_to_pc': 20,
  };

  /// Tools whose execution can cause irreversible or hard-to-undo effects.
  static const Set<String> highRiskTools = {
    'run_shell_command',
    'shizuku_execute',
    'execute_action_waterfall',
    'send_sms',
    'call_contact',
    'make_call',
    'operate_dialer',
    'delete_workflow',
    'cancel_scheduled_workflow',
    'forget',
    'forget_topic',
    'revoke_device_admin',
    'set_default_assistant',
    'request_device_admin',
    'unlock_device',
    'delegate_to_pc',
  };

  /// Single source of truth for tools that require explicit approval (or
  /// denial) when invoked remotely over the bridge daemon or NetMesh.
  static const Set<String> dangerousRemoteTools = {
    ...highRiskTools,
    'computer_use',
    'cua_act',
    'click_element',
    'touch_gesture',
    'input_text',
    'navigate',
    'set_clipboard',
    'get_clipboard',
    'open_application',
    'open_url',
    'open_path',
    'close_app',
    'launch_shortcut',
    'capture_screen',
    'inspect_screen',
    'capture_screen_som',
    'create_calendar_event',
    'share_content',
    'reply_to_notification',
    'dismiss_notification',
    'advance_mission',
    'create_mission',
    'pause_mission',
    'resume_mission',
    'cancel_mission',
    'delete_mission',
    'execute_plan',
    'plan_task',
    'run_workflow',
    'schedule_workflow',
    'save_workflow',
    'spawn_agent',
    'generate_skill',
    'learn_skill',
    'remember',
    'save_memory',
    'sync_memories',
    'sync_workflows',
  };

  /// Catastrophic shell-command patterns — blocked unconditionally.
  /// Matched case-insensitively against the `command` arg of
  /// `run_shell_command`, `shizuku_execute`, and `computer_use` shell
  /// actions.
  static final List<RegExp> catastrophicPatterns = [
    // Fork bomb
    RegExp(r':\(\)\s*\{\s*:\|:&\s*\}\s*;?\s*:'),
    // Recursive delete of filesystem root or home. The target must be
    // exactly `/`, `~`, `/*`, or `$HOME` — `/tmp`-style paths are allowed.
    RegExp(
      r'\brm\s+(?:-[a-zA-Z]*[rf][a-zA-Z]*\s+)+(?:/(?:\s|$)|~(?:\s|/|$)|/\*|\$HOME(?:\s|/|$))',
    ),
    RegExp(r'\brm\s+--no-preserve-root\b'),
    // Disk formatting / raw device writes
    RegExp(r'\bmkfs\b'),
    RegExp(r'\bdd\b[^\n|;&]*\bof=/dev/(sd|nvme|hd|mmcblk|vd)'),
    RegExp(r'>\s*/dev/(sd|nvme|hd|mmcblk|vd)[a-z0-9]*'),
    // Power / boot destruction
    RegExp(
      r'\b(shutdown|reboot|halt|poweroff|init\s+[06]|systemctl\s+(poweroff|reboot|halt))\b',
    ),
    // Permission destruction at root
    RegExp(r'\bchmod\s+-R\s+0?777\s+/(?:\s|$)'),
    // Kill every process
    RegExp(r'\bkill(all)?\s+-9\s+-1\b'),
    RegExp(r"""\bpkill\s+-9\s+-f\s+["']?\*"""),
  ];

  final Map<String, int> _rateLimits;
  final Map<String, List<DateTime>> _callTimestamps = {};

  AgentPolicyEngine({Map<String, int>? rateLimits})
    : _rateLimits = Map.of(rateLimits ?? defaultRateLimits);

  /// Overrides the per-minute limit for [toolName].
  /// Pass 0 or negative to disable rate limiting for that tool.
  void setRateLimit(String toolName, int perMinute) {
    _rateLimits[toolName] = perMinute;
  }

  /// Returns the configured per-minute limit for [toolName], or null.
  int? rateLimitFor(String toolName) => _rateLimits[toolName];

  /// Evaluates a proposed tool call.
  ///
  /// [args] is inspected for catastrophic command payloads on shell-style
  /// tools. Returns a [PolicyDecision]; callers should treat
  /// `decision.allowed == false` as a hard block.
  PolicyDecision evaluate({
    required String toolName,
    required Map<String, dynamic> args,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();

    // 1. Catastrophic command payloads
    final command = _extractCommand(toolName, args);
    if (command != null) {
      for (final pattern in catastrophicPatterns) {
        if (pattern.hasMatch(command)) {
          return PolicyDecision(
            allowed: false,
            risk: PolicyRisk.critical,
            reason:
                'Blocked catastrophic command pattern in "$toolName": '
                '"${_summarize(command)}"',
          );
        }
      }

      if (!_isSafeShellCommand(command) && args['confirmed'] != true) {
        return PolicyDecision(
          allowed: false,
          risk: PolicyRisk.high,
          reason:
              'Shell command requires explicit confirmation for "$toolName". '
              'Set confirmed=true only after the user approves the command.',
        );
      }
    }

    // 2. Rate limiting (sliding 60s window)
    final limit = _rateLimits[toolName];
    if (limit != null && limit > 0) {
      final window = _callTimestamps.putIfAbsent(toolName, () => <DateTime>[]);
      final cutoff = clock.subtract(const Duration(minutes: 1));
      window.removeWhere((t) => t.isBefore(cutoff));
      if (window.length >= limit) {
        return PolicyDecision(
          allowed: false,
          risk: _riskFor(toolName),
          reason:
              'Rate limit exceeded for "$toolName" '
              '($limit calls/minute). Wait before retrying.',
          rateLimited: true,
        );
      }
      window.add(clock);
    }

    return PolicyDecision(
      allowed: true,
      risk: _riskFor(toolName),
      reason: null,
    );
  }

  /// Async variant of [evaluate] that consults [unconfirmedShellAdvisor]
  /// for shell commands that would otherwise be blocked pending explicit
  /// `confirmed=true`. The advisor (typically a NIM decision model) returns
  /// true only when confident the command is safe; catastrophic patterns
  /// and rate limits are unaffected — they still hard-block first.
  Future<PolicyDecision> evaluateAsync({
    required String toolName,
    required Map<String, dynamic> args,
    DateTime? now,
    Future<bool> Function(String command)? unconfirmedShellAdvisor,
  }) async {
    final decision = evaluate(toolName: toolName, args: args, now: now);
    if (decision.allowed || unconfirmedShellAdvisor == null) return decision;
    final reason = decision.reason;
    if (reason == null || !reason.contains('requires explicit confirmation')) {
      return decision;
    }
    final command = _extractCommand(toolName, args);
    if (command == null) return decision;

    bool advisorSafe;
    try {
      advisorSafe = await unconfirmedShellAdvisor(command);
    } catch (_) {
      return decision;
    }
    if (!advisorSafe) return decision;

    // Re-run with the confirmation bit set — catastrophic patterns were
    // already cleared above (they return a different block reason).
    return evaluate(
      toolName: toolName,
      args: {...args, 'confirmed': true},
      now: now,
    );
  }

  /// Resets all recorded call timestamps (used by tests and on policy
  /// configuration changes).
  void resetWindows() => _callTimestamps.clear();

  /// Snapshot of the active policy for UI/status surfaces.
  Map<String, dynamic> status() => {
    'rate_limits': Map<String, int>.from(_rateLimits),
    'high_risk_tools': highRiskTools.toList()..sort(),
    'catastrophic_patterns': catastrophicPatterns.length,
  };

  PolicyRisk _riskFor(String toolName) {
    if (highRiskTools.contains(toolName)) return PolicyRisk.high;
    if (_mutatingTools.contains(toolName)) return PolicyRisk.moderate;
    return PolicyRisk.safe;
  }

  static const Set<String> _mutatingTools = {
    'remember',
    'save_memory',
    'forget',
    'save_workflow',
    'delete_workflow',
    'schedule_workflow',
    'cancel_scheduled_workflow',
    'save_workflow_skill',
    'patch_workflow_skill',
    'rollback_workflow_skill',
    'set_volume',
    'set_ringer_mode',
    'control_media',
    'set_brightness',
    'toggle_flashlight',
    'set_alarm',
    'set_timer',
    'set_clipboard',
    'create_calendar_event',
    'share_content',
    'reply_to_notification',
    'dismiss_notification',
    'move_mouse',
    'scroll_mouse',
    'press_key',
    'hotkey',
    'scroll_screen',
    'capture_screen',
    'capture_screen_som',
    'inspect_screen',
    'register_mcp_server',
    'unregister_mcp_server',
    'create_mission',
    'advance_mission',
    'pause_mission',
    'resume_mission',
    'cancel_mission',
  };

  /// Extracts a shell command string from tools that carry one.
  static String? _extractCommand(String toolName, Map<String, dynamic> args) {
    switch (toolName) {
      case 'run_shell_command':
      case 'shizuku_execute':
        return args['command']?.toString();
      case 'computer_use':
        final action = args['action']?.toString().toLowerCase();
        if (action == 'shell') return args['command']?.toString();
        return null;
      case 'execute_action_waterfall':
        final nested = args['action'] ?? args['command'];
        return nested?.toString();
      default:
        return null;
    }
  }

  static bool _isSafeShellCommand(String command) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return false;

    const safeExecutables = <String>{
      'ls',
      'pwd',
      'echo',
      'cat',
      'head',
      'tail',
      'grep',
      'find',
      'df',
      'du',
      'ps',
      'uptime',
      'whoami',
      'uname',
      'date',
      'which',
    };

    final parts = trimmed.split(RegExp(r'(?:&&|\|\||;|\|)'));
    for (final rawPart in parts) {
      final part = rawPart.trim();
      if (part.isEmpty) continue;
      final executable = part.split(RegExp(r'\s+')).first;
      final basename = executable.split(RegExp(r'[/\\\\]')).last;
      if (!safeExecutables.contains(basename.toLowerCase())) {
        return false;
      }
    }
    return true;
  }

  static String _summarize(String command) {
    final flat = command.replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length > 120 ? '${flat.substring(0, 120)}…' : flat;
  }
}

/// Risk tier assigned to a tool call by [AgentPolicyEngine].
enum PolicyRisk { safe, moderate, high, critical }

/// Outcome of [AgentPolicyEngine.evaluate].
class PolicyDecision {
  final bool allowed;
  final PolicyRisk risk;
  final String? reason;
  final bool rateLimited;

  const PolicyDecision({
    required this.allowed,
    required this.risk,
    this.reason,
    this.rateLimited = false,
  });

  Map<String, dynamic> toJson() => {
    'allowed': allowed,
    'risk': risk.name,
    'reason': reason,
    'rate_limited': rateLimited,
  };
}
