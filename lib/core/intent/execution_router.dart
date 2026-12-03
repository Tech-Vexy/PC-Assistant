import 'intent_resolver.dart';

/// Execution path for an intent.
enum IntentPath {
  /// Direct execution — known deterministic operation.
  direct,

  /// Lightweight reasoning — ambiguous command with multiple targets.
  lightweightReasoning,

  /// Full agent reasoning — complex multi-step task.
  fullAgentReasoning,
}

/// Result of intent classification and routing.
class IntentResolution {
  final IntentPath path;
  final String? resolvedTool;
  final Map<String, dynamic>? resolvedArgs;
  final String? reasoning;
  final double confidence;

  const IntentResolution({
    required this.path,
    this.resolvedTool,
    this.resolvedArgs,
    this.reasoning,
    this.confidence = 0.0,
  });

  @override
  String toString() =>
      'IntentResolution(path=$path, tool=$resolvedTool, confidence=$confidence)';
}

/// Routes resolved intents to appropriate execution paths.
///
/// Based on the intent type, target, and confidence score, decides whether
/// to execute directly, use lightweight reasoning, or defer to full agent reasoning.
class ExecutionRouter {
  /// Minimum confidence for direct execution.
  static const double directConfidenceThreshold = 0.7;

  /// Minimum confidence for lightweight reasoning.
  static const double lightweightConfidenceThreshold = 0.4;

  /// Routes a resolved intent to an execution path.
  IntentResolution route(ResolvedIntent intent) {
    switch (intent.type) {
      case IntentType.unknown:
        return IntentResolution(
          path: IntentPath.fullAgentReasoning,
          reasoning: 'Unknown intent — requires full agent reasoning',
          confidence: intent.confidence,
        );

      case IntentType.openApplication:
        return _routeOpenApplication(intent);

      case IntentType.openSettings:
        return _routeOpenSettings(intent);

      case IntentType.enableSetting:
      case IntentType.disableSetting:
        return _routeSettingToggle(intent);

      case IntentType.controlMedia:
        return _routeMediaControl(intent);

      case IntentType.deviceOperation:
        return _routeDeviceOperation(intent);

      case IntentType.openUrl:
        return _routeOpenUrl(intent);
    }
  }

  IntentResolution _routeOpenApplication(ResolvedIntent intent) {
    if (intent.confidence >= directConfidenceThreshold &&
        intent.target != null) {
      // High confidence with resolved package name → direct execution
      return IntentResolution(
        path: IntentPath.direct,
        resolvedTool: 'open_application',
        resolvedArgs: {
          'package_name': intent.target,
          'label': intent.parameters['label'] ?? intent.target,
        },
        reasoning: 'Resolved app by name with high confidence',
        confidence: intent.confidence,
      );
    }

    if (intent.confidence >= lightweightConfidenceThreshold) {
      // Medium confidence → lightweight reasoning to disambiguate
      return IntentResolution(
        path: IntentPath.lightweightReasoning,
        resolvedTool: 'open_application',
        resolvedArgs: {
          'requested_name': intent.parameters['requestedName'] ?? intent.target,
        },
        reasoning: 'App name partially matched — needs disambiguation',
        confidence: intent.confidence,
      );
    }

    // Low confidence → full agent reasoning
    return IntentResolution(
      path: IntentPath.fullAgentReasoning,
      reasoning: 'Could not resolve app name — needs full reasoning',
      confidence: intent.confidence,
    );
  }

  IntentResolution _routeOpenSettings(ResolvedIntent intent) {
    return IntentResolution(
      path: IntentPath.direct,
      resolvedTool: 'open_settings',
      resolvedArgs: {},
      reasoning: 'Direct settings open command',
      confidence: intent.confidence,
    );
  }

  IntentResolution _routeSettingToggle(ResolvedIntent intent) {
    final isEnable = intent.type == IntentType.enableSetting;

    if (intent.confidence >= directConfidenceThreshold &&
        intent.target != null) {
      // Known setting → direct execution
      final capabilityId =
          '${intent.target}.${isEnable ? 'enable' : 'disable'}';
      return IntentResolution(
        path: IntentPath.direct,
        resolvedTool: 'device_operation',
        resolvedArgs: {
          'operation': capabilityId,
          'target': intent.target,
        },
        reasoning: 'Known setting toggle with high confidence',
        confidence: intent.confidence,
      );
    }

    if (intent.confidence >= lightweightConfidenceThreshold) {
      return IntentResolution(
        path: IntentPath.lightweightReasoning,
        resolvedTool: 'device_operation',
        resolvedArgs: {
          'action': isEnable ? 'enable' : 'disable',
          'target': intent.target,
        },
        reasoning: 'Setting partially matched — needs disambiguation',
        confidence: intent.confidence,
      );
    }

    return IntentResolution(
      path: IntentPath.fullAgentReasoning,
      reasoning: 'Unknown setting — needs full reasoning',
      confidence: intent.confidence,
    );
  }

  IntentResolution _routeMediaControl(ResolvedIntent intent) {
    final action = intent.target;
    if (action != null) {
      return IntentResolution(
        path: IntentPath.direct,
        resolvedTool: 'media_control',
        resolvedArgs: {'action': action},
        reasoning: 'Direct media control command',
        confidence: intent.confidence,
      );
    }

    return IntentResolution(
      path: IntentPath.fullAgentReasoning,
      reasoning: 'Media control without action — needs reasoning',
      confidence: intent.confidence,
    );
  }

  IntentResolution _routeDeviceOperation(ResolvedIntent intent) {
    final operation = intent.target;
    if (operation != null && intent.confidence >= directConfidenceThreshold) {
      return IntentResolution(
        path: IntentPath.direct,
        resolvedTool: 'device_operation',
        resolvedArgs: {
          'operation': operation,
          ...intent.parameters,
        },
        reasoning: 'Direct device operation',
        confidence: intent.confidence,
      );
    }

    if (operation != null) {
      return IntentResolution(
        path: IntentPath.lightweightReasoning,
        resolvedTool: 'device_operation',
        resolvedArgs: {
          'operation': operation,
          ...intent.parameters,
        },
        reasoning: 'Device operation with medium confidence',
        confidence: intent.confidence,
      );
    }

    return IntentResolution(
      path: IntentPath.fullAgentReasoning,
      reasoning: 'Device operation without target — needs reasoning',
      confidence: intent.confidence,
    );
  }

  IntentResolution _routeOpenUrl(ResolvedIntent intent) {
    final url = intent.target;
    if (url != null) {
      return IntentResolution(
        path: IntentPath.direct,
        resolvedTool: 'open_url',
        resolvedArgs: {'url': url},
        reasoning: 'Direct URL open command',
        confidence: intent.confidence,
      );
    }

    return IntentResolution(
      path: IntentPath.fullAgentReasoning,
      reasoning: 'URL not extracted — needs reasoning',
      confidence: intent.confidence,
    );
  }
}
