import 'dart:async';

import '../device_context/device_context_engine.dart';
import 'intent_resolver.dart';
import 'execution_router.dart';

/// Main Intent-to-Action Compiler.
///
/// Sits between user input and ToolDispatcher as a pre-dispatch interceptor.
/// Receives user input, queries the Device Context Engine for context,
/// classifies the intent, and returns an [IntentResolution] with the
/// execution path, resolved tool, arguments, and confidence score.
class IntentCompiler {
  final DeviceContextEngine _dce;
  late final IntentResolver _resolver;
  late final ExecutionRouter _router;

  /// Broadcast stream of intent resolutions for debugging/logging.
  final _resolutionController =
      StreamController<IntentResolution>.broadcast();

  Stream<IntentResolution> get resolutionStream => _resolutionController.stream;

  IntentCompiler(this._dce) {
    _resolver = IntentResolver(_dce);
    _router = ExecutionRouter();
  }

  /// Compiles user input into an intent resolution.
  ///
  /// Returns an [IntentResolution] indicating the execution path,
  /// resolved tool name, arguments, reasoning, and confidence score.
  IntentResolution compile(String input) {
    if (input.trim().isEmpty) {
      return const IntentResolution(
        path: IntentPath.fullAgentReasoning,
        reasoning: 'Empty input — requires full agent reasoning',
        confidence: 0.0,
      );
    }

    // Step 1: Resolve the intent from natural language
    final resolved = _resolver.resolve(input);

    // Step 2: Route to execution path
    final resolution = _router.route(resolved);

    // Step 3: Broadcast for logging
    _resolutionController.add(resolution);

    return resolution;
  }

  /// Checks whether an input can be handled directly without model calls.
  bool canHandleDirectly(String input) {
    final resolution = compile(input);
    return resolution.path == IntentPath.direct;
  }

  /// Returns a summary of available intent patterns for agent prompts.
  Map<String, dynamic> getIntentPatterns() {
    return {
      'openApplication': {
        'patterns': ['open X', 'launch X', 'start X', 'run X', 'X app'],
        'example': 'Open YouTube',
      },
      'openSettings': {
        'patterns': ['open settings', 'go to settings'],
        'example': 'Open Settings',
      },
      'enableSetting': {
        'patterns': ['enable X', 'turn on X', 'switch on X'],
        'example': 'Enable Bluetooth',
      },
      'disableSetting': {
        'patterns': ['disable X', 'turn off X', 'switch off X'],
        'example': 'Turn off Wi-Fi',
      },
      'controlMedia': {
        'patterns': ['play', 'pause', 'next', 'previous', 'stop'],
        'example': 'Play music',
      },
      'deviceOperation': {
        'patterns': ['get battery', 'set volume', 'lock screen'],
        'example': 'Set volume to 50%',
      },
      'openUrl': {
        'patterns': ['open URL', 'go to URL'],
        'example': 'Open https://example.com',
      },
    };
  }

  /// Disposes the stream controller.
  void dispose() {
    _resolutionController.close();
  }
}
