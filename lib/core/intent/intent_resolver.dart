import '../device_context/device_context_engine.dart';

/// Types of intents the resolver can recognize.
enum IntentType {
  openApplication,
  enableSetting,
  disableSetting,
  controlMedia,
  deviceOperation,
  openUrl,
  openSettings,
  unknown,
}

/// A resolved intent with extracted parameters.
class ResolvedIntent {
  final IntentType type;
  final String? target;
  final Map<String, dynamic> parameters;
  final double confidence;

  const ResolvedIntent({
    required this.type,
    this.target,
    this.parameters = const {},
    this.confidence = 0.0,
  });

  ResolvedIntent copyWith({
    IntentType? type,
    String? target,
    Map<String, dynamic>? parameters,
    double? confidence,
  }) {
    return ResolvedIntent(
      type: type ?? this.type,
      target: target ?? this.target,
      parameters: parameters ?? this.parameters,
      confidence: confidence ?? this.confidence,
    );
  }

  @override
  String toString() =>
      'ResolvedIntent($type, target=$target, confidence=$confidence)';
}

/// Resolves natural language input to structured intents.
///
/// Uses pattern matching and the device context engine to classify
/// user requests into known intent types with confidence scores.
class IntentResolver {
  final DeviceContextEngine _dce;

  /// Confidence threshold for direct execution.
  static const double directThreshold = 0.7;

  /// Confidence threshold for lightweight reasoning.
  static const double lightweightThreshold = 0.4;

  IntentResolver(this._dce);

  /// Resolves a user input string to an intent.
  ResolvedIntent resolve(String input) {
    if (input.trim().isEmpty) {
      return const ResolvedIntent(
        type: IntentType.unknown,
        confidence: 0.0,
      );
    }

    final lower = input.toLowerCase().trim();

    // Try each resolver in order of specificity
    final resolvers = [
      _resolveOpenApplication,
      _resolveOpenSettings,
      _resolveEnableDisableSetting,
      _resolveControlMedia,
      _resolveDeviceOperation,
      _resolveOpenUrl,
    ];

    ResolvedIntent? bestMatch;
    double bestConfidence = 0.0;

    for (final resolver in resolvers) {
      final result = resolver(lower);
      if (result != null && result.confidence > bestConfidence) {
        bestMatch = result;
        bestConfidence = result.confidence;
      }
    }

    return bestMatch ??
        const ResolvedIntent(type: IntentType.unknown, confidence: 0.0);
  }

  ResolvedIntent? _resolveOpenApplication(String input) {
    // Patterns: "open X", "launch X", "start X", "run X", "X app"
    final openPatterns = [
      RegExp(r'^open\s+(.+)$'),
      RegExp(r'^launch\s+(.+)$'),
      RegExp(r'^start\s+(.+)$'),
      RegExp(r'^run\s+(.+)$'),
      RegExp(r'^(?:the\s+)?(.+?)\s+app$'),
      RegExp(r'^go\s+to\s+(.+)$'),
    ];

    for (final pattern in openPatterns) {
      final match = pattern.firstMatch(input);
      if (match != null) {
        final target = match.group(1)?.trim();
        if (target != null && target.isNotEmpty) {
          // Try to resolve against inventory
          final app = _dce.findAppByLabel(target);
          if (app != null) {
            return ResolvedIntent(
              type: IntentType.openApplication,
              target: app.packageName,
              parameters: {
                'label': app.label,
                'requestedName': target,
              },
              confidence: 0.9,
            );
          }

          // Fuzzy match
          final fuzzy = _dce.searchInventory(target);
          if (fuzzy.isNotEmpty) {
            return ResolvedIntent(
              type: IntentType.openApplication,
              target: fuzzy.first.packageName,
              parameters: {
                'label': fuzzy.first.label,
                'requestedName': target,
              },
              confidence: 0.6,
            );
          }

          // No match in inventory — still return intent for lightweight reasoning
          return ResolvedIntent(
            type: IntentType.openApplication,
            target: target,
            parameters: {'requestedName': target},
            confidence: 0.3,
          );
        }
      }
    }

    // Direct app name (e.g., "YouTube", "Chrome")
    final app = _dce.findAppByLabel(input);
    if (app != null) {
      return ResolvedIntent(
        type: IntentType.openApplication,
        target: app.packageName,
        parameters: {'label': app.label},
        confidence: 0.5,
      );
    }

    return null;
  }

  ResolvedIntent? _resolveOpenSettings(String input) {
    final settingsPatterns = [
      RegExp(r'^open\s+settings$'),
      RegExp(r'^go\s+to\s+settings$'),
      RegExp(r'^settings$'),
    ];

    for (final pattern in settingsPatterns) {
      if (pattern.hasMatch(input)) {
        return const ResolvedIntent(
          type: IntentType.openSettings,
          confidence: 0.95,
        );
      }
    }

    return null;
  }

  ResolvedIntent? _resolveEnableDisableSetting(String input) {
    // Patterns: "enable X", "disable X", "turn on X", "turn off X", "switch on X", "switch off X"
    final enablePatterns = [
      RegExp(r'^(?:enable|turn\s+on|switch\s+on)\s+(.+)$'),
      RegExp(r'^(?:disable|turn\s+off|switch\s+off)\s+(.+)$'),
    ];

    final settingMap = {
      'bluetooth': 'bluetooth',
      'wifi': 'wifi',
      'wi-fi': 'wifi',
      'wi fi': 'wifi',
      'hotspot': 'hotspot',
      'location': 'location',
      'gps': 'location',
      'nfc': 'nfc',
      'dark mode': 'dark_mode',
      'dark': 'dark_mode',
      'airplane': 'airplane_mode',
      'airplane mode': 'airplane_mode',
      'do not disturb': 'dnd',
      'dnd': 'dnd',
      'silent': 'silent_mode',
      'flashlight': 'flashlight',
      'torch': 'flashlight',
    };

    for (var i = 0; i < enablePatterns.length; i++) {
      final match = enablePatterns[i].firstMatch(input);
      if (match != null) {
        final target = match.group(1)?.trim().toLowerCase();
        if (target != null) {
          final setting = settingMap[target];
          if (setting != null) {
            final isEnable = i == 0;
            return ResolvedIntent(
              type: isEnable
                  ? IntentType.enableSetting
                  : IntentType.disableSetting,
              target: setting,
              parameters: {'requestedName': target},
              confidence: 0.9,
            );
          }

          // Unknown setting — return for lightweight reasoning
          return ResolvedIntent(
            type: i == 0 ? IntentType.enableSetting : IntentType.disableSetting,
            target: target,
            parameters: {'requestedName': target},
            confidence: 0.3,
          );
        }
      }
    }

    return null;
  }

  ResolvedIntent? _resolveControlMedia(String input) {
    final mediaPatterns = {
      RegExp(r'^(?:play|resume)\b'): 'play',
      RegExp(r'^pause\b'): 'pause',
      RegExp(r'^(?:next|skip\s*(?:to\s*)?next?)\b'): 'next',
      RegExp(r'^(?:previous|back|skip\s*(?:to\s*)?back)\b'): 'previous',
      RegExp(r'^(?:stop)\b'): 'stop',
    };

    for (final entry in mediaPatterns.entries) {
      if (entry.key.hasMatch(input)) {
        return ResolvedIntent(
          type: IntentType.controlMedia,
          target: entry.value,
          confidence: 0.85,
        );
      }
    }

    return null;
  }

  ResolvedIntent? _resolveDeviceOperation(String input) {
    final operations = {
      RegExp(r'^(?:get\s+)?battery\b'): 'get_battery',
      RegExp(r'^(?:get\s+)?volume\b'): 'get_volume',
      RegExp(r'^(?:set\s+)?volume\s+(\d+)%?'): 'set_volume',
      RegExp(r'^(?:get\s+)?brightness\b'): 'get_brightness',
      RegExp(r'^(?:set\s+)?brightness\s+(\d+)%?'): 'set_brightness',
      RegExp(r'^(?:get\s+)?clipboard\b'): 'get_clipboard',
      RegExp(r'^(?:set\s+)?clipboard\s+(.+)'): 'set_clipboard',
      RegExp(r'^(?:get\s+)?network\b'): 'get_network',
      RegExp(r'^lock\s*(?:screen)?\b'): 'lock_screen',
      RegExp(r'^(?:set\s+)?(?:alarm|timer)\b'): 'set_alarm_timer',
    };

    for (final entry in operations.entries) {
      final match = entry.key.firstMatch(input);
      if (match != null) {
        final params = <String, dynamic>{};
        if (match.groupCount >= 1 && match.group(1) != null) {
          params['value'] = match.group(1);
        }
        return ResolvedIntent(
          type: IntentType.deviceOperation,
          target: entry.value,
          parameters: params,
          confidence: 0.85,
        );
      }
    }

    return null;
  }

  ResolvedIntent? _resolveOpenUrl(String input) {
    final urlPattern = RegExp(r'https?://\S+|www\.\S+');
    final match = urlPattern.firstMatch(input);
    if (match != null) {
      return ResolvedIntent(
        type: IntentType.openUrl,
        target: match.group(0),
        confidence: 0.9,
      );
    }

    // "open https://..." or "go to https://..."
    final openUrlPattern = RegExp(r'^(?:open|go\s+to)\s+(https?://\S+)');
    final openMatch = openUrlPattern.firstMatch(input);
    if (openMatch != null) {
      return ResolvedIntent(
        type: IntentType.openUrl,
        target: openMatch.group(1),
        confidence: 0.95,
      );
    }

    return null;
  }
}
