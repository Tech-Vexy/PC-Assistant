import '../database/local_database.dart';

/// Executes mission steps through the provided dispatcher callback.
typedef MissionStepExecutor = Future<Map<String, dynamic>> Function(
  String toolName,
  Map<String, dynamic> args,
);

/// Long-running objective engine.
///
/// A mission is a persisted goal decomposed into ordered tool steps —
/// the same step shape used by plans and workflows
/// (`{tool, args, description}`). Unlike a one-shot `execute_plan`, a
/// mission is **resumable**: its cursor and status live in SQLite, so an
/// interrupted mission can be advanced again later (or after an app
/// restart) and continues where it left off.
///
/// Failure policy: a failed step does not abort the mission. The cursor
/// stays on the failed step and `consecutive_failures` increments; after
/// [maxConsecutiveFailures] the mission is marked `failed`. Fixing the
/// underlying issue and calling `advance` again resumes it.
class MissionEngine {
  final LocalDatabase db;
  final MissionStepExecutor executeStep;

  /// Consecutive step failures tolerated before a mission is marked failed.
  final int maxConsecutiveFailures;

  /// Default cap on steps executed per [advance] call so a single tool
  /// call doesn't run an unbounded sequence.
  static const int defaultMaxStepsPerAdvance = 10;

  MissionEngine({
    required this.db,
    required this.executeStep,
    this.maxConsecutiveFailures = 3,
  });

  /// Creates (or replaces) a mission from [goal] and [steps].
  /// Step shape: `{tool: string, args: {...}, description?: string}`.
  Map<String, dynamic> createMission({
    String? missionId,
    required String goal,
    required List<Map<String, dynamic>> steps,
  }) {
    if (goal.trim().isEmpty) {
      return {'status': 'error', 'error': 'goal is required'};
    }
    if (steps.isEmpty) {
      return {'status': 'error', 'error': 'mission requires at least one step'};
    }
    // Mission-control tools may not appear as steps — a mission advancing
    // itself (directly or transitively) would recurse without bound.
    const controlTools = {
      'create_mission',
      'advance_mission',
      'pause_mission',
      'resume_mission',
      'cancel_mission',
      'delete_mission',
    };
    for (final step in steps) {
      final tool = step['tool']?.toString() ?? '';
      if (tool.isEmpty) {
        return {
          'status': 'error',
          'error': 'every mission step requires a "tool" field',
        };
      }
      if (controlTools.contains(tool)) {
        return {
          'status': 'error',
          'error': 'mission steps cannot use mission-control tools '
              '($tool would recurse without bound)',
        };
      }
    }

    final id = missionId ??
        'mission_${DateTime.now().microsecondsSinceEpoch}';
    db.saveMission(missionId: id, goal: goal, steps: steps);
    return {
      'status': 'created',
      'mission_id': id,
      'goal': goal,
      'total_steps': steps.length,
      'message': 'Mission created. Call advance_mission to execute steps.',
    };
  }

  /// Returns a mission with its decoded steps and computed progress.
  Map<String, dynamic>? getMission(String missionId) {
    final mission = db.getMission(missionId);
    if (mission == null) return null;
    final rawSteps = mission['steps'];
    final steps = rawSteps is List ? rawSteps : const [];
    final cursor = (mission['cursor'] as num?)?.toInt() ?? 0;
    return {
      ...mission,
      'progress': {
        'completed': cursor,
        'total': steps.length,
        'percent': steps.isEmpty
            ? 0
            : ((cursor / steps.length) * 100).round(),
      },
    };
  }

  /// Lists missions, optionally filtered by status.
  Map<String, dynamic> listMissions({String? status, int limit = 100}) {
    final missions = db
        .listMissions(status: status, limit: limit)
        .map(_withProgress)
        .toList();
    return {'count': missions.length, 'missions': missions};
  }

  /// Advances [missionId] by up to [maxSteps] steps (default
  /// [defaultMaxStepsPerAdvance]). Returns per-step results and the
  /// mission's updated state. Safe to call repeatedly — it resumes from
  /// the persisted cursor.
  Future<Map<String, dynamic>> advance({
    required String missionId,
    int? maxSteps,
  }) async {
    final mission = db.getMission(missionId);
    if (mission == null) {
      return {'status': 'error', 'error': 'Mission "$missionId" not found'};
    }
    final status = mission['status']?.toString() ?? 'active';
    if (status != 'active') {
      return {
        'status': 'noop',
        'mission_id': missionId,
        'mission_status': status,
        'message': status == 'paused'
            ? 'Mission is paused; call resume_mission first.'
            : 'Mission is $status; nothing to advance.',
      };
    }

    final rawSteps = mission['steps'];
    final steps = (rawSteps is List ? rawSteps : const [])
        .whereType<Map>()
        .map((s) => Map<String, dynamic>.from(s))
        .toList();
    var cursor = (mission['cursor'] as num?)?.toInt() ?? 0;
    var failures = (mission['consecutive_failures'] as num?)?.toInt() ?? 0;
    final cap = (maxSteps ?? defaultMaxStepsPerAdvance).clamp(1, 100);
    final results = <Map<String, dynamic>>[];

    while (cursor < steps.length && results.length < cap) {
      final step = steps[cursor];
      final tool = step['tool'].toString();
      final args = step['args'] is Map
          ? Map<String, dynamic>.from(step['args'] as Map)
          : <String, dynamic>{};

      Map<String, dynamic> stepRes;
      try {
        stepRes = await executeStep(tool, args);
      } catch (e) {
        stepRes = {'status': 'error', 'error': e.toString()};
      }

      final stepStatus = stepRes['status']?.toString();
      final failed = stepRes.containsKey('error') ||
          stepStatus == 'error' ||
          stepStatus == 'blocked' ||
          stepStatus == 'denied' ||
          stepStatus == 'device_locked' ||
          stepStatus == 'policy_blocked';

      results.add({
        'step': cursor + 1,
        'tool': tool,
        'description': step['description'],
        'failed': failed,
        'result': stepRes,
      });

      if (failed) {
        failures++;
        final lastError = (stepRes['error'] ??
                stepRes['security_alert'] ??
                stepRes['reason'] ??
                'step failed')
            .toString();
        final newStatus = failures >= maxConsecutiveFailures
            ? 'failed'
            : status;
        db.updateMissionProgress(
          missionId: missionId,
          cursor: cursor, // retry this step on the next advance
          status: newStatus,
          consecutiveFailures: failures,
          lastError: lastError,
        );
        return {
          'status': newStatus == 'failed' ? 'failed' : 'stalled',
          'mission_id': missionId,
          'failed_step': cursor + 1,
          'consecutive_failures': failures,
          'last_error': lastError,
          'results': results,
          'mission': getMission(missionId),
        };
      }

      cursor++;
      failures = 0;
      db.updateMissionProgress(
        missionId: missionId,
        cursor: cursor,
        status: 'active',
        consecutiveFailures: 0,
        lastError: null,
      );
    }

    final completed = cursor >= steps.length;
    if (completed) {
      db.updateMissionProgress(
        missionId: missionId,
        cursor: cursor,
        status: 'completed',
        consecutiveFailures: 0,
        lastError: null,
      );
    }

    return {
      'status': completed ? 'completed' : 'advanced',
      'mission_id': missionId,
      'steps_executed': results.length,
      'results': results,
      'mission': getMission(missionId),
    };
  }

  /// Pauses an active mission (stops further advancement until resumed).
  Map<String, dynamic> pause(String missionId) =>
      _setStatus(missionId, 'paused', allowedFrom: const {'active'});

  /// Resumes a paused or failed mission (returns it to `active` and
  /// clears the consecutive-failure counter so the stalled step retries).
  Map<String, dynamic> resume(String missionId) {
    final result = _setStatus(
      missionId,
      'active',
      allowedFrom: const {'paused', 'failed'},
      resetFailures: true,
    );
    return result;
  }

  /// Cancels a mission permanently. The record is kept for audit.
  Map<String, dynamic> cancel(String missionId) =>
      _setStatus(missionId, 'cancelled',
          allowedFrom: const {'active', 'paused', 'failed'});

  /// Deletes a mission record entirely.
  Map<String, dynamic> delete(String missionId) {
    final ok = db.deleteMission(missionId);
    return {
      'status': ok ? 'deleted' : 'not_found',
      'mission_id': missionId,
    };
  }

  Map<String, dynamic> _setStatus(
    String missionId,
    String newStatus, {
    required Set<String> allowedFrom,
    bool resetFailures = false,
  }) {
    final mission = db.getMission(missionId);
    if (mission == null) {
      return {'status': 'error', 'error': 'Mission "$missionId" not found'};
    }
    final current = mission['status']?.toString() ?? '';
    if (!allowedFrom.contains(current)) {
      return {
        'status': 'error',
        'error': 'Cannot move mission from "$current" to "$newStatus"',
      };
    }
    db.updateMissionProgress(
      missionId: missionId,
      cursor: (mission['cursor'] as num?)?.toInt() ?? 0,
      status: newStatus,
      consecutiveFailures: resetFailures
          ? 0
          : (mission['consecutive_failures'] as num?)?.toInt() ?? 0,
      lastError: mission['last_error']?.toString(),
    );
    return {
      'status': 'ok',
      'mission_id': missionId,
      'mission_status': newStatus,
      'mission': getMission(missionId),
    };
  }

  Map<String, dynamic> _withProgress(Map<String, dynamic> mission) {
    final rawSteps = mission['steps'];
    final steps = rawSteps is List ? rawSteps : const [];
    final cursor = (mission['cursor'] as num?)?.toInt() ?? 0;
    return {
      ...mission,
      'progress': {
        'completed': cursor,
        'total': steps.length,
        'percent':
            steps.isEmpty ? 0 : ((cursor / steps.length) * 100).round(),
      },
    };
  }
}
