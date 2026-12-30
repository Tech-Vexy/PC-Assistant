import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import '../generated/accessibility_api.g.dart';
import '../generated/device_events_api.g.dart';
import '../generated/device_operations_api.g.dart';
import 'device_operations_pigeon_service.dart';
import 'telephony_service.dart';

/// Dart interface to the native Android Accessibility & Foreground services
class AndroidBridge {
  static const MethodChannel _channel =
      MethodChannel('com.veldrine.zen_ai/bridge');

  static final _activePackageController = StreamController<String>.broadcast();
  static final _shieldAlertController = StreamController<String>.broadcast();
  static final _trayActionController = StreamController<String>.broadcast();
  static final _hotwordController =
      StreamController<Map<String, String?>>.broadcast();
  static final _micPermissionController = StreamController<bool>.broadcast();
  static final _partialTranscriptController =
      StreamController<String>.broadcast();
  static final _ttsStateController = StreamController<bool>.broadcast();
  static final _audioRmsController = StreamController<double>.broadcast();
  static final _notificationPostedController =
      StreamController<Map<String, dynamic>>.broadcast();
  static final _approvalResolvedController =
      StreamController<Map<String, dynamic>>.broadcast();

  static bool _handlerInitialized = false;
  TelephonyService? _telephonyService;
  DeviceOperationsPigeonService? _deviceOpsService;

  final bool _isAndroid;
  final Future<dynamic> Function(String method, Map<String, dynamic>? args)?
      _mockMethodHandler;
  final AccessibilityHostApi _accessibilityApi;
  bool get isAndroid => _isAndroid;

  AndroidBridge({
    bool? isAndroid,
    Future<dynamic> Function(String method, Map<String, dynamic>? args)?
        mockMethodHandler,
    AccessibilityHostApi? accessibilityApi,
    DeviceOperationsHostApi? deviceOpsApi,
  })  : _isAndroid = isAndroid ?? Platform.isAndroid,
        _mockMethodHandler = mockMethodHandler,
        _accessibilityApi = accessibilityApi ?? AccessibilityHostApi() {
    _initHandler();
    if (_isAndroid && _mockMethodHandler == null) {
      _telephonyService = TelephonyService.instance;
      _deviceOpsService = DeviceOperationsPigeonService.custom(
        hostApi: deviceOpsApi,
        isAndroid: _isAndroid,
      );
    }
  }

  Future<T?> _invoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (_mockMethodHandler != null) {
      final res = await _mockMethodHandler(method, args);
      return res as T?;
    }
    return _channel.invokeMethod<T>(method, args);
  }

  void _initHandler() {
    if (_handlerInitialized || !_isAndroid) return;
    _handlerInitialized = true;

    DeviceEventsFlutterApi.setUp(_AndroidBridgeEventsHandler());

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onActivePackageChanged') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        if (args != null) {
          final pkg = args['packageName'] as String?;
          final isProtected = args['isProtected'] as bool? ?? false;

          if (pkg != null) {
            _activePackageController.add(pkg);
            if (isProtected) {
              _shieldAlertController.add(pkg);
            }
          }
        }
      } else if (call.method == 'onTrayAction') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        final action = args?['action'] as String?;
        if (action != null) {
          _trayActionController.add(action);
        }
      } else if (call.method == 'onHotwordDetected') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        if (args != null) {
          final hotword = args['hotword'] as String? ?? 'hey assistant';
          final command = args['command'] as String?;
          _hotwordController.add({'hotword': hotword, 'command': command});
        }
      } else if (call.method == 'onMicrophonePermissionGranted') {
        _micPermissionController.add(true);
      } else if (call.method == 'onPartialTranscript') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        final text = args?['text'] as String?;
        if (text != null && text.isNotEmpty) {
          _partialTranscriptController.add(text);
        }
      } else if (call.method == 'onTtsStarted') {
        _ttsStateController.add(true);
      } else if (call.method == 'onTtsCompleted') {
        _ttsStateController.add(false);
      } else if (call.method == 'onAudioRmsChanged') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        final rms = args?['rms'] as num?;
        if (rms != null) {
          _audioRmsController.add(rms.toDouble());
        }
      } else if (call.method == 'onNotificationPosted') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        if (args != null) {
          _notificationPostedController.add(Map<String, dynamic>.from(args));
        }
      } else if (call.method == 'onApprovalResolved') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        if (args != null) {
          _approvalResolvedController.add(Map<String, dynamic>.from(args));
        }
      }
    });
  }

  /// Emits a synthetic active-package transition for automated security tests.
  void emitTestActivePackage(String packageName, {bool isProtected = false}) {
    _activePackageController.add(packageName);
    if (isProtected) {
      _shieldAlertController.add(packageName);
    }
  }

  /// Emits a synthetic posted notification for automated workflow tests.
  void emitTestNotificationPosted(Map<String, dynamic> notification) {
    _notificationPostedController.add(notification);
  }

  /// Stream of active foreground package names reported by AccessibilityService
  Stream<String> get activePackageStream => _activePackageController.stream;

  /// Stream emitting when a protected package (SIM Toolkit, Banking) enters the foreground
  Stream<String> get shieldAlertStream => _shieldAlertController.stream;

  /// Stream of top bar tray actions (toggle_voice, exit)
  Stream<String> get trayActionStream => _trayActionController.stream;

  /// Stream emitting when an on-device hotword ("Hey Assistant", "OK Google") is spotted
  Stream<Map<String, String?>> get hotwordStream => _hotwordController.stream;

  /// Stream emitting when microphone permission is granted at runtime
  Stream<bool> get microphonePermissionStream =>
      _micPermissionController.stream;

  /// Stream of live in-progress speech transcription before sentence completion
  Stream<String> get partialTranscriptStream =>
      _partialTranscriptController.stream;

  /// Stream emitting true when on-device TTS is speaking, false when completed
  Stream<bool> get isSpeakingStream => _ttsStateController.stream;

  /// Stream of raw audio input volume (RMS dB) for reactive voice UI
  Stream<double> get audioRmsStream => _audioRmsController.stream;

  /// Stream of scrubbed incoming notifications from AssistantNotificationListenerService
  Stream<Map<String, dynamic>> get notificationPostedStream =>
      _notificationPostedController.stream;

  /// Stream emitting when an approval was resolved from a shade
  /// notification action ({id, approved}) while the app was backgrounded.
  Stream<Map<String, dynamic>> get approvalResolvedStream =>
      _approvalResolvedController.stream;

  /// Pushes bridge backend credentials to the native approval notifier so
  /// shade actions can resolve approvals without the Flutter engine.
  /// Held in native memory only — never persisted.
  Future<void> configureApprovalBackend({
    required String serverUrl,
    String? authToken,
    String? signingSecret,
  }) async {
    if (!_isAndroid) return;
    try {
      await _invoke<bool>('configureApprovalBackend', {
        'serverUrl': serverUrl,
        'authToken': authToken,
        'signingSecret': signingSecret,
      });
    } catch (_) {}
  }

  /// Reconciles heads-up approval notifications with [items]
  /// ({id, tool, args_preview, sensitive}). Non-sensitive items get
  /// inline Approve/Deny actions; sensitive items only offer "Review"
  /// (the biometric step-up lives in the app).
  Future<void> showApprovalNotifications(
      List<Map<String, dynamic>> items) async {
    if (!_isAndroid) return;
    try {
      await _invoke<bool>('showApprovalNotifications', {'items': items});
    } catch (_) {}
  }

  /// Cancels all posted approval notifications.
  Future<void> dismissApprovalNotifications() async {
    if (!_isAndroid) return;
    try {
      await _invoke<bool>('dismissApprovalNotifications');
    } catch (_) {}
  }

  /// Retrieves list of installed launcher applications (appName, packageName)
  Future<List<Map<String, String>>> getInstalledApps() async {
    if (!_isAndroid) return [];
    try {
      final List<dynamic>? raw =
          await _invoke<List<dynamic>>('getInstalledApps');
      if (raw == null) return [];
      return raw.map((item) => Map<String, String>.from(item as Map)).toList();
    } catch (_) {
      return [];
    }
  }

  /// Returns true if the user has granted Package Usage Stats (Usage Access) permission.
  /// This is an AppOps permission that must be granted via Settings — not a runtime permission.
  Future<bool> isUsageAccessGranted() async {
    if (!_isAndroid) return true;
    try {
      final bool? granted = await _invoke<bool>('isUsageAccessGranted');
      return granted ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Opens the Android Usage Access Settings page so the user can grant Package Usage Stats.
  Future<void> requestUsageAccess() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('requestUsageAccess');
    } catch (_) {}
  }

  /// Checks if the AssistantAccessibilityService has been enabled by the user in Android Settings
  Future<bool> isAccessibilityEnabled() async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      final bool? enabled = await _invoke<bool>('isAccessibilityEnabled');
      return enabled ?? false;
    }
    try {
      return await _accessibilityApi.isAccessibilityEnabled();
    } catch (_) {
      try {
        final bool? enabled = await _invoke<bool>('isAccessibilityEnabled');
        return enabled ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Opens the system Accessibility Settings page
  Future<void> openAccessibilitySettings() async {
    if (!_isAndroid) return;
    if (_mockMethodHandler != null) {
      await _channel.invokeMethod('openAccessibilitySettings');
      return;
    }
    try {
      await _accessibilityApi.openAccessibilitySettings();
    } catch (_) {
      try {
        await _channel.invokeMethod('openAccessibilitySettings');
      } catch (_) {}
    }
  }

  /// Clicks a UI node matching the given visible text or viewId
  Future<bool> clickByText(String text, {String? viewId}) async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      final bool? result = await _invoke<bool>('clickByText', {
        'text': text,
        'viewId': viewId,
      });
      return result ?? false;
    }
    try {
      return await _accessibilityApi.clickByText(text, viewId);
    } catch (_) {
      try {
        final bool? result = await _invoke<bool>('clickByText', {
          'text': text,
          'viewId': viewId,
        });
        return result ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Synchronizes custom blacklisted packages to the native AssistantAccessibilityService
  Future<void> updateProtectedPackages(List<String> packages) async {
    if (!_isAndroid) return;
    if (_mockMethodHandler != null) {
      try {
        await _invoke<dynamic>(
            'updateProtectedPackages', {'packages': packages});
      } catch (_) {}
      return;
    }
    try {
      await _accessibilityApi.updateProtectedPackages(packages);
    } catch (_) {
      try {
        await _invoke<dynamic>(
            'updateProtectedPackages', {'packages': packages});
      } catch (_) {}
    }
  }

  /// Injects a touch tap at screen coordinates (x, y)
  Future<bool> injectTap(double x, double y) async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      final bool? result = await _invoke<bool>('injectTap', {'x': x, 'y': y});
      return result ?? false;
    }
    try {
      return await _accessibilityApi.injectTap(TapRequest(x: x, y: y));
    } catch (_) {
      try {
        final bool? result = await _invoke<bool>('injectTap', {'x': x, 'y': y});
        return result ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Injects a touch swipe gesture from (startX, startY) to (endX, endY)
  Future<bool> injectSwipe(
    double startX,
    double startY,
    double endX,
    double endY, {
    int durationMs = 300,
  }) async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      final bool? result = await _invoke<bool>('injectSwipe', {
        'startX': startX,
        'startY': startY,
        'endX': endX,
        'endY': endY,
        'durationMs': durationMs,
      });
      return result ?? false;
    }
    try {
      return await _accessibilityApi.injectSwipe(SwipeRequest(
        startX: startX,
        startY: startY,
        endX: endX,
        endY: endY,
        durationMs: durationMs,
      ));
    } catch (_) {
      try {
        final bool? result = await _invoke<bool>('injectSwipe', {
          'startX': startX,
          'startY': startY,
          'endX': endX,
          'endY': endY,
          'durationMs': durationMs,
        });
        return result ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Performs global system navigation
  /// Actions: 1 = BACK, 2 = HOME, 3 = RECENTS, 4 = NOTIFICATIONS
  Future<bool> performNavigation(int action) async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      final bool? result =
          await _invoke<bool>('performNavigation', {'action': action});
      return result ?? false;
    }
    try {
      return await _accessibilityApi.performNavigation(action);
    } catch (_) {
      try {
        final bool? result =
            await _invoke<bool>('performNavigation', {'action': action});
        return result ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Dumps non-sensitive semantic view hierarchy of the active window
  Future<List<Map<String, dynamic>>> dumpWindowHierarchy() async {
    if (!_isAndroid) return [];
    try {
      final List<dynamic>? raw =
          await _invoke<List<dynamic>>('dumpWindowHierarchy');
      if (raw == null) return [];
      return raw.map((item) => Map<String, dynamic>.from(item as Map)).toList();
    } catch (_) {
      return [];
    }
  }

  /// Retrieves the currently active foreground package name
  Future<String?> getActivePackageName() async {
    if (!_isAndroid) return null;
    return await _invoke<String?>('getActivePackageName');
  }

  /// Starts the persistent background foreground service with ongoing notification
  Future<void> startForegroundService() async {
    if (!_isAndroid) return;
    await _channel.invokeMethod('startForegroundService');
  }

  /// Stops the background foreground service
  Future<void> stopForegroundService() async {
    if (!_isAndroid) return;
    await _channel.invokeMethod('stopForegroundService');
  }

  /// Whether the SYSTEM_ALERT_WINDOW (draw over other apps) permission is granted
  Future<bool> canDrawOverlays() async {
    if (!_isAndroid) return false;
    try {
      return await _invoke<bool>('canDrawOverlays') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Opens the system "Display over other apps" permission screen
  Future<void> openOverlayPermissionSettings() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('openOverlayPermissionSettings');
    } catch (_) {}
  }

  /// Shows or hides the floating onscreen assistant button overlay
  Future<void> setFloatingButton(bool enabled) async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('setFloatingButton', {'enabled': enabled});
    } catch (_) {}
  }

  /// Checks if the application is exempt from Android battery optimization / Doze mode
  Future<bool> isBatteryOptimizationIgnored() async {
    if (!_isAndroid) return true;
    try {
      final bool? isIgnored =
          await _invoke<bool>('isBatteryOptimizationIgnored');
      return isIgnored ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Requests exemption from Android battery optimization to ensure always-on background operation
  Future<void> requestIgnoreBatteryOptimization() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('requestIgnoreBatteryOptimization');
    } catch (_) {}
  }

  /// Minimizes the app to the background without destroying the activity (moveTaskToBack)
  Future<void> minimizeApp() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('minimizeApp');
    } catch (_) {}
  }

  /// Checks if POST_NOTIFICATIONS permission is granted (Android 13+)
  Future<bool> isNotificationPermissionGranted() async {
    if (!_isAndroid) return true;
    try {
      final bool? granted =
          await _invoke<bool>('isNotificationPermissionGranted');
      return granted ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Prompts the user for POST_NOTIFICATIONS permission on Android 13+
  Future<void> requestNotificationPermission() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('requestNotificationPermission');
    } catch (_) {}
  }

  /// Checks if RECORD_AUDIO microphone permission is granted
  Future<bool> isMicrophonePermissionGranted() async {
    if (!_isAndroid) return true;
    try {
      final bool? granted =
          await _invoke<bool>('isMicrophonePermissionGranted');
      return granted ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Prompts the user for microphone runtime permission
  Future<void> requestMicrophonePermission() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('requestMicrophonePermission');
    } catch (_) {}
  }

  /// Launches an application via native Android Intent without spawning child OS processes
  Future<bool> launchApp(String packageName) async {
    if (!_isAndroid) return false;
    try {
      return await _deviceOpsService?.launchApp(packageName) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Updates the top bar tray notification and Quick Settings tile status
  Future<void> updateTrayStatus(
      {required bool isActive, String? statusText}) async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('updateTrayStatus', {
        'isActive': isActive,
        'statusText': statusText,
      });
    } catch (_) {}
  }

  /// Streams raw 24kHz PCM16 audio bytes to native AudioTrack in AssistantForegroundService
  Future<void> writeAudioChunk(Uint8List bytes) async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('writeAudioChunk', {'bytes': bytes});
    } catch (_) {}
  }

  /// Flushes native AudioTrack playback immediately upon interruption/barge-in
  Future<void> flushAudio() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('flushAudio');
    } catch (_) {}
  }

  /// Captures a JPEG screenshot via AccessibilityService (Android 11+)
  /// Returns null if the foreground application is protected by SensitiveAppGuard.
  Future<Uint8List?> takeScreenCapture() async {
    if (!_isAndroid) return null;
    if (_mockMethodHandler != null) {
      final dynamic raw = await _invoke<dynamic>('takeScreenCapture');
      if (raw is Uint8List) {
        return raw;
      } else if (raw is List) {
        return Uint8List.fromList(raw.cast<int>());
      }
      return null;
    }
    try {
      return await _accessibilityApi.takeScreenCapture();
    } catch (_) {
      try {
        final dynamic raw = await _invoke<dynamic>('takeScreenCapture');
        if (raw is Uint8List) {
          return raw;
        } else if (raw is List) {
          return Uint8List.fromList(raw.cast<int>());
        }
        return null;
      } catch (_) {
        return null;
      }
    }
  }

  /// Captures a screenshot fused with `FLAG_RETRIEVE_INTERACTIVE_WINDOWS`
  /// bounds and numbered Set-of-Mark (`#1..#N`) overlays for unlabeled/canvas UI.
  Future<Map<String, dynamic>> captureScreenWithSom({
    bool annotateAllInteractive = false,
  }) async {
    if (!_isAndroid) {
      return const {
        'status': 'unsupported',
        'redacted': false,
        'som_marks': <Map<String, dynamic>>[],
      };
    }
    if (_mockMethodHandler != null) {
      try {
        final raw = await _invoke<Map<dynamic, dynamic>>(
          'captureScreenWithSom',
          {'annotateAllInteractive': annotateAllInteractive},
        );
        if (raw == null) {
          return const {
            'status': 'error',
            'redacted': false,
            'som_marks': <Map<String, dynamic>>[],
          };
        }
        final map = Map<String, dynamic>.from(raw);
        final rawMarks = map['som_marks'];
        if (rawMarks is List) {
          map['som_marks'] = rawMarks
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
        return map;
      } catch (e) {
        return {
          'status': 'error',
          'error': e.toString(),
          'som_marks': <Map<String, dynamic>>[],
        };
      }
    }

    try {
      final dto =
          await _accessibilityApi.captureScreenWithSom(annotateAllInteractive);
      final rawMarks = dto.somMarks;
      return {
        'status': dto.status,
        'redacted': dto.redacted,
        if (dto.screenshotJpeg != null) 'jpeg_bytes': dto.screenshotJpeg,
        'som_marks': rawMarks
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList(),
        if (dto.error != null) 'error': dto.error,
      };
    } catch (e) {
      try {
        final raw = await _invoke<Map<dynamic, dynamic>>(
          'captureScreenWithSom',
          {'annotateAllInteractive': annotateAllInteractive},
        );
        if (raw != null) {
          final map = Map<String, dynamic>.from(raw);
          final rawMarks = map['som_marks'];
          if (rawMarks is List) {
            map['som_marks'] = rawMarks
                .whereType<Map>()
                .map((m) => Map<String, dynamic>.from(m))
                .toList();
          }
          return map;
        }
      } catch (_) {}

      return {
        'status': 'error',
        'error': e.toString(),
        'som_marks': <Map<String, dynamic>>[],
      };
    }
  }

  /// Waits for `TYPE_WINDOW_CONTENT_CHANGED` events to settle (`quietWindowMs`
  /// quiet window, default 200ms) and returns the post-action UI tree hash.
  Future<Map<String, dynamic>> waitForUiSettled({
    int quietWindowMs = 200,
    int maxWaitMs = 1500,
  }) async {
    if (!_isAndroid) {
      return const {'settled': true, 'waited_ms': 0, 'ui_tree_hash': 'desktop'};
    }
    if (_mockMethodHandler != null) {
      try {
        final raw = await _invoke<Map<dynamic, dynamic>>(
          'waitForUiSettled',
          {
            'quietWindowMs': quietWindowMs,
            'maxWaitMs': maxWaitMs,
          },
        );
        return raw != null
            ? Map<String, dynamic>.from(raw)
            : const {'settled': true, 'waited_ms': 0};
      } catch (_) {
        return const {'settled': true, 'waited_ms': 0};
      }
    }

    try {
      final dto =
          await _accessibilityApi.waitForUiSettled(quietWindowMs, maxWaitMs);
      return {
        'settled': dto.settled,
        'waited_ms': dto.waitedMs,
        if (dto.uiTreeHash != null) 'ui_tree_hash': dto.uiTreeHash,
      };
    } catch (_) {
      try {
        final raw = await _invoke<Map<dynamic, dynamic>>(
          'waitForUiSettled',
          {
            'quietWindowMs': quietWindowMs,
            'maxWaitMs': maxWaitMs,
          },
        );
        return raw != null
            ? Map<String, dynamic>.from(raw)
            : const {'settled': true, 'waited_ms': 0};
      } catch (_) {
        return const {'settled': true, 'waited_ms': 0};
      }
    }
  }

  /// Queries system modal interrupts (`PermissionController`, low-battery
  /// dialog, or incoming phone call).
  Future<Map<String, dynamic>> getSystemInterruptState() async {
    if (!_isAndroid) {
      return const {'interrupted': false, 'interrupt_type': 'none'};
    }
    if (_mockMethodHandler != null) {
      try {
        final raw =
            await _invoke<Map<dynamic, dynamic>>('getSystemInterruptState');
        return raw != null
            ? Map<String, dynamic>.from(raw)
            : const {'interrupted': false, 'interrupt_type': 'none'};
      } catch (_) {
        return const {'interrupted': false, 'interrupt_type': 'none'};
      }
    }

    try {
      final dto = await _accessibilityApi.getSystemInterruptState();
      return {
        'interrupted': dto.interrupted,
        'interrupt_type': dto.interruptType,
        'call_state': dto.callState,
        'is_permission_dialog': dto.isPermissionDialog,
        'is_low_battery_dialog': dto.isLowBatteryDialog,
      };
    } catch (_) {
      try {
        final raw =
            await _invoke<Map<dynamic, dynamic>>('getSystemInterruptState');
        return raw != null
            ? Map<String, dynamic>.from(raw)
            : const {'interrupted': false, 'interrupt_type': 'none'};
      } catch (_) {
        return const {'interrupted': false, 'interrupt_type': 'none'};
      }
    }
  }

  /// Auto-resolves an Android runtime permission dialog when pre-approved.
  Future<bool> resolvePermissionModal({required bool allow}) async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      try {
        final ok = await _invoke<bool>(
          'resolvePermissionModal',
          {'allow': allow},
        );
        return ok ?? false;
      } catch (_) {
        return false;
      }
    }

    try {
      return await _accessibilityApi.resolvePermissionModal(allow);
    } catch (_) {
      try {
        final ok = await _invoke<bool>(
          'resolvePermissionModal',
          {'allow': allow},
        );
        return ok ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Injects text into an editable input field
  Future<bool> inputText(String text, {String? viewId}) async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      try {
        final bool? success = await _invoke<bool>('inputText', {
          'text': text,
          'viewId': viewId,
        });
        return success ?? false;
      } catch (_) {
        return false;
      }
    }

    try {
      return await _accessibilityApi.inputText(text, viewId);
    } catch (_) {
      try {
        final bool? success = await _invoke<bool>('inputText', {
          'text': text,
          'viewId': viewId,
        });
        return success ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Performs a scroll action (forward = down, backward = up)
  Future<bool> scroll({bool forward = true}) async {
    if (!_isAndroid) return false;
    if (_mockMethodHandler != null) {
      try {
        final bool? success =
            await _invoke<bool>('scroll', {'forward': forward});
        return success ?? false;
      } catch (_) {
        return false;
      }
    }

    try {
      return await _accessibilityApi.scroll(forward);
    } catch (_) {
      try {
        final bool? success =
            await _invoke<bool>('scroll', {'forward': forward});
        return success ?? false;
      } catch (_) {
        return false;
      }
    }
  }

  /// Starts on-device continuous hotword listening ("Hey Assistant", "OK Google")
  /// Automatically prompts for runtime RECORD_AUDIO permission if not already granted.
  Future<bool> startHotwordListening({List<String>? hotwords}) async {
    if (!_isAndroid) return false;
    try {
      final hasPerm = await isMicrophonePermissionGranted();
      if (!hasPerm) {
        await requestMicrophonePermission();
      }
      final bool? result = await _invoke<bool>('startHotwordListening', {
        if (hotwords != null) 'hotwords': hotwords,
      });
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Stops on-device hotword listening
  Future<void> stopHotwordListening() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('stopHotwordListening');
    } catch (_) {}
  }

  /// Checks if continuous hotword listening is active
  Future<bool> isHotwordListening() async {
    if (!_isAndroid) return false;
    try {
      final bool? result = await _invoke<bool>('isHotwordListening');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Speaks text using on-device TextToSpeech
  Future<bool> speakText(String text) async {
    if (!_isAndroid) return false;
    try {
      final bool? ok = await _invoke<bool>('speakText', {'text': text});
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Halts any active TextToSpeech playback
  Future<void> stopSpeaking() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('stopSpeaking');
    } catch (_) {}
  }

  // --- TELEPHONY METHODS ---

  /// Initialize telephony service (SMS and calls)
  Future<bool> initializeTelephony() async {
    if (!_isAndroid || _telephonyService == null) return false;
    return await _telephonyService!.initialize();
  }

  /// Send SMS message
  Future<Map<String, dynamic>> sendSms({
    required String phoneNumber,
    required String message,
  }) async {
    if (!_isAndroid || _telephonyService == null) {
      return {
        'status': 'error',
        'error': 'Telephony not available on this platform'
      };
    }
    return await _telephonyService!.sendSms(
      phoneNumber: phoneNumber,
      message: message,
    );
  }

  /// Query SMS messages
  Future<Map<String, dynamic>> getSmsMessages({
    String kind = 'inbox',
    int limit = 50,
  }) async {
    if (!_isAndroid || _telephonyService == null) {
      return {
        'status': 'error',
        'error': 'Telephony not available on this platform'
      };
    }
    return await _telephonyService!.getSmsMessages(kind: kind, limit: limit);
  }

  /// Dispatches a direct native Android Intent for system actions
  /// (e.g. dial, sms, settings, alarm, camera, web_search, browse)
  Future<bool> launchSystemIntent({
    required String action,
    String? uri,
    Map<String, dynamic>? extras,
  }) async {
    if (!_isAndroid) return false;
    try {
      final bool? ok = await _invoke<bool>('launchSystemIntent', {
        'action': action,
        if (uri != null) 'uri': uri,
        if (extras != null) 'extras': extras,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Make a phone call via direct Android Intent
  Future<Map<String, dynamic>> makeCall(String phoneNumber) async {
    if (!_isAndroid) {
      return {
        'status': 'error',
        'error': 'Telephony not available on this platform'
      };
    }
    final ok = await launchSystemIntent(
      action: 'dial',
      uri: 'tel:${Uri.encodeComponent(phoneNumber)}',
    );
    return {
      'status': ok ? 'calling' : 'error',
      'phone_number': phoneNumber,
      'method': 'direct_intent',
    };
  }

  /// Operates the device default dialer app directly via Accessibility UI automation:
  /// opens dialer, searches/fills contact, clicks Call button, and selects SIM card if prompted.
  Future<Map<String, dynamic>> operateDialerCall({
    String? contactName,
    String? phoneNumber,
    int simSlot = 1,
    String? simName,
  }) async {
    if (!_isAndroid) {
      return {
        'status': 'error',
        'error': 'Dialer UI automation is only supported on Android',
      };
    }

    try {
      final res = await _channel
          .invokeMethod<Map<dynamic, dynamic>>('operateDialerCall', {
        'contactName': contactName ?? '',
        'phoneNumber': phoneNumber ?? '',
        'simSlot': simSlot,
        if (simName != null) 'simName': simName,
      });

      return res != null
          ? Map<String, dynamic>.from(res)
          : {
              'status': 'calling',
              'contact_name': contactName,
              'phone_number': phoneNumber,
              'sim_slot': simSlot,
              'method': 'dialer_ui_automation',
            };
    } catch (e) {
      return {
        'status': 'error',
        'error': e.toString(),
      };
    }
  }

  /// Get network information
  Future<Map<String, dynamic>> getNetworkInfo() async {
    if (!_isAndroid || _telephonyService == null) {
      return {
        'status': 'error',
        'error': 'Telephony not available on this platform'
      };
    }
    return await _telephonyService!.getNetworkInfo();
  }

  /// Check if telephony is available
  Future<bool> isTelephonyAvailable() async {
    if (!_isAndroid || _telephonyService == null) return false;
    return await _telephonyService!.isTelephonyAvailable();
  }

  // --- CONTACTS, DEFAULT ASSISTANT & DEVICE ADMIN ELEVATION ---

  /// Queries device contacts with an optional name/number filter
  Future<List<Map<String, String>>> getContacts({String? query}) async {
    if (!_isAndroid) return [];
    try {
      final List<dynamic>? raw = await _invoke<List<dynamic>>(
        'getContacts',
        {'query': query},
      );
      if (raw == null) return [];
      return raw.map((item) => Map<String, String>.from(item as Map)).toList();
    } catch (_) {
      return [];
    }
  }

  /// Checks if Device Assistant is active as an Android Device Administrator
  Future<bool> isDeviceAdminActive() async {
    if (!_isAndroid) return false;
    try {
      final bool? active = await _invoke<bool>('isDeviceAdminActive');
      return active ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Queries rich Device Admin, Keyguard lock, biometric, encryption, and
  /// brute-force intrusion freeze posture on Android.
  Future<Map<String, dynamic>> getDeviceAdminStatus() async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.getDeviceAdminStatus() ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Checks whether the Android Keyguard / screen lock is currently engaged.
  Future<bool> isDeviceLocked() async {
    if (!_isAndroid) return false;
    try {
      return await _deviceOpsService?.isDeviceLocked() ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Launches the system prompt to grant Device Administrator elevation
  Future<void> requestDeviceAdmin() async {
    if (!_isAndroid) return;
    try {
      await _deviceOpsService?.requestDeviceAdmin();
    } catch (_) {}
  }

  /// Revokes Device Administrator privileges after verifying owner identity
  /// via OS BiometricPrompt / Device Credential.
  Future<Map<String, dynamic>> revokeDeviceAdmin() async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'revokeDeviceAdmin',
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Updates the native assistant unlock policy after verifying owner identity
  /// via OS BiometricPrompt / Device Credential.
  Future<Map<String, dynamic>> setAssistantUnlockEnabled(bool enabled) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'setAssistantUnlockEnabled',
        {'enabled': enabled},
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Prompts the owner for Biometric / Device Credential confirmation.
  Future<Map<String, dynamic>> verifyOwnerCredential({String? reason}) async {
    if (!_isAndroid) {
      return const {'status': 'verified', 'verified': true};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'verifyOwnerCredential',
        {if (reason != null) 'reason': reason},
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'cancelled', 'verified': false};
    } catch (e) {
      return {'status': 'error', 'verified': false, 'error': e.toString()};
    }
  }

  /// Immediately locks the device screen using Device Policy Manager
  Future<bool> lockDeviceNow() async {
    if (!_isAndroid) return false;
    try {
      final bool? ok = await _invoke<bool>('lockDeviceNow');
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Wakes the display and invokes Android `KeyguardManager.requestDismissKeyguard`
  /// (hands-free with Face Unlock / Extend Unlock / Trusted Watch, or native
  /// Biometric prompt — never stores or types PINs; refuses insecure swipe
  /// lockscreens and freezes after failed attempts).
  Future<Map<String, dynamic>> unlockDevice() async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'unlockDevice',
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Opens the Android system settings to set this app as Default Digital Assistant
  Future<void> openDefaultAssistantSettings() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('openDefaultAssistantSettings');
    } catch (_) {}
  }

  /// Checks if Notification Listener Service permission is granted
  Future<bool> isNotificationListenerEnabled() async {
    if (!_isAndroid) return false;
    try {
      final bool? enabled =
          await _invoke<bool>('isNotificationListenerEnabled');
      return enabled ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Opens the system Notification Listener Access settings screen
  Future<void> openNotificationListenerSettings() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod('openNotificationListenerSettings');
    } catch (_) {}
  }

  /// Fetches currently active incoming notifications posted by device applications
  Future<List<Map<String, dynamic>>> getActiveNotifications() async {
    if (!_isAndroid) return [];
    try {
      final List<dynamic>? raw =
          await _invoke<List<dynamic>>('getActiveNotifications');
      if (raw == null) return [];
      return raw.map((item) => Map<String, dynamic>.from(item as Map)).toList();
    } catch (_) {
      return [];
    }
  }

  /// Directly sends an inline reply to a notification using its RemoteInput action
  Future<bool> replyToNotification(String key, String replyText) async {
    if (!_isAndroid) return false;
    try {
      final bool? replied = await _invoke<bool>(
        'replyToNotification',
        {
          'key': key,
          'replyText': replyText,
        },
      );
      return replied ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Dismisses a posted notification by its StatusBarNotification key
  Future<bool> dismissNotification(String key) async {
    if (!_isAndroid) return false;
    try {
      final bool? dismissed =
          await _invoke<bool>('dismissNotification', {'key': key});
      return dismissed ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Whether the double-tap Volume Down voice shortcut is enabled
  /// (requires the accessibility service for key-event interception).
  Future<bool> isVolumeShortcutEnabled() async {
    if (!_isAndroid) return false;
    try {
      final bool? enabled = await _invoke<bool>('isVolumeShortcutEnabled');
      return enabled ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Enables or disables the double-tap Volume Down voice shortcut
  Future<void> setVolumeShortcutEnabled(bool enabled) async {
    if (!_isAndroid) return;
    try {
      await _invoke<bool>('setVolumeShortcutEnabled', {'enabled': enabled});
    } catch (_) {}
  }

  // --- HARDWARE & SYSTEM DEVICE OPERATIONS ---

  /// Queries battery charge percentage, charging state, power source, and temp.
  Future<Map<String, dynamic>> getBatteryStatus() async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.getBatteryStatus() ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Queries internal storage usage and system RAM metrics.
  Future<Map<String, dynamic>> getStorageInfo() async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.getStorageInfo() ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Queries current volume percentage and ringer mode for [stream].
  Future<Map<String, dynamic>> getVolume({String stream = 'media'}) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.getVolume(stream: stream) ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Sets or adjusts audio volume for [stream] (`media`, `ring`, `alarm`, etc).
  Future<Map<String, dynamic>> setVolume({
    String stream = 'media',
    int? level,
    String? action,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.setVolume(
            stream: stream,
            level: level,
            action: action,
          ) ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Updates Android ringer / Do Not Disturb mode (`normal`, `vibrate`, `silent`).
  Future<Map<String, dynamic>> setRingerMode(String mode) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.setRingerMode(mode) ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Dispatches media playback control (`play`, `pause`, `play_pause`, `next`, `previous`, `stop`).
  Future<Map<String, dynamic>> controlMedia(String command) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.controlMedia(command) ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Adjusts display brightness (`0-100`) or toggles adaptive auto-brightness.
  Future<Map<String, dynamic>> setBrightness({int? level, bool? auto}) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.setBrightness(level: level, auto: auto) ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Toggles the rear camera LED torch / flashlight on or off.
  Future<Map<String, dynamic>> toggleFlashlight({required bool enabled}) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      return await _deviceOpsService?.toggleFlashlight(enabled: enabled) ??
          const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Schedules a clock alarm via `AlarmClock.ACTION_SET_ALARM`.
  Future<Map<String, dynamic>> setAlarm({
    required int hour,
    required int minutes,
    String? message,
    bool skipUi = true,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'setAlarm',
        {
          'hour': hour,
          'minutes': minutes,
          if (message != null) 'message': message,
          'skipUi': skipUi,
        },
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Starts a countdown timer via `AlarmClock.ACTION_SET_TIMER`.
  Future<Map<String, dynamic>> setTimer({
    required int seconds,
    String? message,
    bool skipUi = true,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'setTimer',
        {
          'seconds': seconds,
          if (message != null) 'message': message,
          'skipUi': skipUi,
        },
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Creates a calendar event via `CalendarContract.Events.CONTENT_URI`.
  Future<Map<String, dynamic>> createCalendarEvent({
    required String title,
    String? description,
    String? location,
    int? beginMs,
    int? endMs,
    bool allDay = false,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'createCalendarEvent',
        {
          'title': title,
          if (description != null) 'description': description,
          if (location != null) 'location': location,
          if (beginMs != null) 'beginMs': beginMs,
          if (endMs != null) 'endMs': endMs,
          'allDay': allDay,
        },
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Shares plain text or a URL via the native Android Sharesheet.
  Future<Map<String, dynamic>> shareContent({
    required String text,
    String? subject,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'shareContent',
        {
          'text': text,
          if (subject != null) 'subject': subject,
        },
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Opens a targeted Android system settings panel (e.g. `wifi`, `bluetooth`).
  Future<bool> openSystemSettings({String? panel}) async {
    if (!_isAndroid) return false;
    try {
      return await _deviceOpsService?.openSystemSettings(panel: panel) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Queries `LauncherApps` pinned/dynamic/manifest shortcuts for `<50ms`
  /// Tier-1 fast-path execution.
  Future<List<Map<String, dynamic>>> getAppShortcuts({
    String? packageName,
  }) async {
    if (!_isAndroid) return [];
    try {
      final raw = await _invoke<List<dynamic>>(
        'getAppShortcuts',
        {if (packageName != null) 'packageName': packageName},
      );
      if (raw == null) return [];
      return raw
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Launches a `LauncherApps` shortcut directly (`<50ms` Tier-1 fast path).
  Future<Map<String, dynamic>> launchAppShortcut({
    required String packageName,
    required String shortcutId,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'launchAppShortcut',
        {
          'packageName': packageName,
          'shortcutId': shortcutId,
        },
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Queries Shizuku UserService / ADB binder availability and permission.
  Future<Map<String, dynamic>> getShizukuStatus() async {
    if (!_isAndroid) {
      return const {
        'status': 'unsupported',
        'installed': false,
        'binder_alive': false,
        'authorized': false,
      };
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>('getShizukuStatus');
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {
              'status': 'unavailable',
              'installed': false,
              'binder_alive': false,
              'authorized': false,
            };
    } catch (e) {
      return {
        'status': 'error',
        'installed': false,
        'binder_alive': false,
        'authorized': false,
        'error': e.toString(),
      };
    }
  }

  /// Requests Shizuku binder runtime authorization from the Shizuku Manager app.
  Future<bool> requestShizukuPermission() async {
    if (!_isAndroid) return false;
    try {
      final ok = await _invoke<bool>('requestShizukuPermission');
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Executes a policy-checked ADB-level command via Shizuku (Tier 2).
  Future<Map<String, dynamic>> executeShizukuCommand(
    String command, {
    int timeoutSec = 10,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'executeShizukuCommand',
        {'command': command, 'timeoutSec': timeoutSec},
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Toggles a privileged Android setting (`wifi`, `mobile_data`, `bluetooth`,
  /// `nfc`, `airplane_mode`, `statusbar`) via Shizuku (Tier 2).
  Future<Map<String, dynamic>> toggleShizukuSetting({
    required String setting,
    required bool enabled,
  }) async {
    if (!_isAndroid) {
      return const {'status': 'error', 'error': 'Android only'};
    }
    try {
      final raw = await _invoke<Map<dynamic, dynamic>>(
        'toggleShizukuSetting',
        {'setting': setting, 'enabled': enabled},
      );
      return raw != null
          ? Map<String, dynamic>.from(raw)
          : const {'status': 'error', 'error': 'Unavailable'};
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Scans installed packages for `AutofillService`, `SMS_RETRIEVED`, and
  /// biometric financial capabilities to augment `SensitiveAppGuard`.
  Future<List<String>> scanDynamicSensitivePackages() async {
    if (!_isAndroid) return const [];
    try {
      final raw = await _invoke<List<dynamic>>('scanDynamicSensitivePackages');
      if (raw == null) return const [];
      return raw.map((e) => e.toString()).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Opens Zen's App Info screen so Android 13/14+ users can tap
  /// `⋮ → Allow restricted settings` before enabling Accessibility/Notification.
  Future<bool> openRestrictedSettingsAppInfo() async {
    if (!_isAndroid) return false;
    try {
      final ok = await _invoke<bool>('openRestrictedSettingsAppInfo');
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }
}

class _AndroidBridgeEventsHandler implements DeviceEventsFlutterApi {
  @override
  void onActivePackageChanged(PackageChangedEventDto event) {
    AndroidBridge._activePackageController.add(event.packageName);
    if (event.isProtected) {
      AndroidBridge._shieldAlertController.add(event.packageName);
    }
  }

  @override
  void onHotwordDetected(HotwordEventDto event) {
    AndroidBridge._hotwordController.add({
      'hotword': event.hotword,
      'command': event.command,
    });
  }

  @override
  void onAudioRmsChanged(double rms) {
    AndroidBridge._audioRmsController.add(rms);
  }

  @override
  void onPartialTranscript(String text) {
    if (text.isNotEmpty) {
      AndroidBridge._partialTranscriptController.add(text);
    }
  }

  @override
  void onTtsStateChanged(bool isSpeaking) {
    AndroidBridge._ttsStateController.add(isSpeaking);
  }

  @override
  void onNotificationPosted(NotificationPostedDto event) {
    AndroidBridge._notificationPostedController.add({
      'key': event.key,
      'id': event.id,
      'packageName': event.packageName,
      'title': event.title,
      'text': event.text,
      'subText': event.subText,
      'timestamp': event.timestamp,
      'canReply': event.canReply,
      'otpRedacted': event.otpRedacted,
    });
  }

  @override
  void onTrayAction(String action) {
    AndroidBridge._trayActionController.add(action);
  }

  @override
  void onMicrophonePermissionGranted() {
    AndroidBridge._micPermissionController.add(true);
  }
}
