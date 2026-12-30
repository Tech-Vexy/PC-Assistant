import 'package:flutter/foundation.dart';

/// Outcome of an approval decision attempt.
enum ApprovalOutcome {
  /// The decision was delivered to the bridge/daemon that raised it.
  resolved,

  /// Step-up verification (biometric / device credential) was cancelled
  /// or failed — the decision was NOT sent.
  stepUpFailed,

  /// The decision could not be delivered (bridge unreachable, unknown
  /// id, resolver not wired yet, …).
  failed,
}

/// Central queue for human-in-the-loop approval requests raised by remote
/// devices over the PC bridge / bridge daemon.
///
/// Replaces the home-screen-only inline approval card: [ApprovalGateHost]
/// (mounted at the app root) observes this center and presents a modal
/// popup over whatever screen is active, so approvals no longer require
/// navigating back to the chat.
///
/// Sensitive tools additionally require step-up verification — on Android
/// the platform biometric / device-credential prompt via
/// `AndroidBridge.verifyOwnerCredential` — before the decision is sent.
class ApprovalCenter extends ChangeNotifier {
  final List<Map<String, dynamic>> _pending = <Map<String, dynamic>>[];

  /// Pending approvals, oldest-first is NOT guaranteed — newest arrive
  /// at the front.
  List<Map<String, dynamic>> get pending =>
      List<Map<String, dynamic>>.unmodifiable(_pending);

  /// Delivers `(approvalId, approved)` to the originating bridge/daemon.
  /// Injected by the owner of the `PcBridgeClient` (HomeScreen).
  Future<bool> Function(String approvalId, bool approved)? resolver;

  /// Step-up verifier for sensitive approvals — returns true when the
  /// user proved presence (biometric / device credential). When null the
  /// platform has no step-up and approval falls back to the explicit
  /// Approve tap alone.
  Future<bool> Function(String reason)? stepUp;

  /// Tools whose approval requires step-up verification. Covers the
  /// irreversible / host-control surface: destructive shell, messaging,
  /// calls, device-admin changes, remote GUI control, and screen capture.
  /// Routine writes (memory, workflows, clipboard) stay single-tap.
  static const Set<String> sensitiveApprovalTools = {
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
    'computer_use',
    'cua_act',
    'click_element',
    'touch_gesture',
    'input_text',
    'navigate',
    'capture_screen',
    'capture_screen_som',
    'inspect_screen',
  };

  /// Best-effort tool name extraction across bridge/daemon payload shapes.
  static String toolNameOf(Map<String, dynamic> item) {
    final raw = item['tool'] ??
        item['tool_name'] ??
        item['action'] ??
        item['name'] ??
        'remote action';
    return raw.toString();
  }

  static bool requiresStepUp(Map<String, dynamic> item) =>
      sensitiveApprovalTools.contains(toolNameOf(item));

  static String? idOf(Map<String, dynamic> item) =>
      item['id']?.toString();

  /// Adds or replaces an approval (deduplicated by id, newest first).
  void upsert(Map<String, dynamic> item) {
    final id = idOf(item);
    if (id == null || id.isEmpty) return;
    _pending.removeWhere((e) => idOf(e) == id);
    _pending.insert(0, Map<String, dynamic>.from(item));
    notifyListeners();
  }

  /// Removes an approval by id (e.g. on `approval_resolved` events).
  void remove(String id) {
    final before = _pending.length;
    _pending.removeWhere((e) => idOf(e) == id);
    if (_pending.length != before) notifyListeners();
  }

  /// Replaces the whole queue with a freshly-polled snapshot. Skips
  /// notification when the id set is unchanged so the 3 s poll does not
  /// rebuild listeners needlessly.
  void replaceAll(Iterable<Map<String, dynamic>> items) {
    final next = items
        .map((e) => Map<String, dynamic>.from(e))
        .where((e) => (idOf(e) ?? '').isNotEmpty)
        .toList();
    final sameIds = next.length == _pending.length &&
        next.every((e) => _pending.any((p) => idOf(p) == idOf(e)));
    if (sameIds) return;
    _pending
      ..clear()
      ..addAll(next);
    notifyListeners();
  }

  void clear() {
    if (_pending.isEmpty) return;
    _pending.clear();
    notifyListeners();
  }

  /// Delivers a decision for [item]. Sensitive approvals run step-up
  /// verification first; a failed/cancelled verification returns
  /// [ApprovalOutcome.stepUpFailed] without contacting the bridge.
  Future<ApprovalOutcome> resolve(
    Map<String, dynamic> item,
    bool approved,
  ) async {
    final id = idOf(item);
    if (id == null || id.isEmpty) return ApprovalOutcome.failed;

    if (approved && requiresStepUp(item)) {
      final verify = stepUp;
      final ok = verify == null
          ? true
          : await verify(
              'Approve ${toolNameOf(item)}',
            ).catchError((_) => false);
      if (!ok) return ApprovalOutcome.stepUpFailed;
    }

    final fn = resolver;
    if (fn == null) return ApprovalOutcome.failed;
    bool delivered;
    try {
      delivered = await fn(id, approved);
    } catch (_) {
      delivered = false;
    }
    if (delivered) remove(id);
    return delivered ? ApprovalOutcome.resolved : ApprovalOutcome.failed;
  }
}
