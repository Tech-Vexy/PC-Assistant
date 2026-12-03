import 'dart:async';

import '../database/local_database.dart';
import 'context_confidence.dart';

/// Represents the current real-time state of the device.
class LiveDeviceState {
  final String? foregroundPackage;
  final String? foregroundLabel;
  final double batteryLevel;
  final bool isCharging;
  final String networkType;
  final bool isScreenOn;
  final int updatedAt;
  final double confidence;

  const LiveDeviceState({
    this.foregroundPackage,
    this.foregroundLabel,
    this.batteryLevel = -1.0,
    this.isCharging = false,
    this.networkType = 'unknown',
    this.isScreenOn = true,
    required this.updatedAt,
    this.confidence = 1.0,
  });

  factory LiveDeviceState.empty() {
    return const LiveDeviceState(updatedAt: 0, confidence: 0.0);
  }

  factory LiveDeviceState.fromMap(Map<String, dynamic> map) {
    return LiveDeviceState(
      foregroundPackage: map['foregroundPackage'] as String?,
      foregroundLabel: map['foregroundLabel'] as String?,
      batteryLevel: (map['batteryLevel'] as num?)?.toDouble() ?? -1.0,
      isCharging: map['isCharging'] as bool? ?? false,
      networkType: map['networkType'] as String? ?? 'unknown',
      isScreenOn: map['isScreenOn'] as bool? ?? true,
      updatedAt: map['updatedAt'] as int? ?? 0,
      confidence: (map['confidence'] as num?)?.toDouble() ?? 1.0,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'foregroundPackage': foregroundPackage,
      'foregroundLabel': foregroundLabel,
      'batteryLevel': batteryLevel,
      'isCharging': isCharging,
      'networkType': networkType,
      'isScreenOn': isScreenOn,
      'updatedAt': updatedAt,
      'confidence': confidence,
    };
  }

  /// Returns a fresh confidence score based on last update time.
  double getFreshConfidence() {
    return ContextConfidence.computeConfidence(
      updatedAt,
      freshness: ContextConfidence.dynamicFreshness,
    );
  }

  /// Returns the staleness level for this state.
  StalenessLevel get staleness {
    return ContextConfidence.getStalenessLevel(getFreshConfidence());
  }

  LiveDeviceState copyWith({
    String? foregroundPackage,
    String? foregroundLabel,
    double? batteryLevel,
    bool? isCharging,
    String? networkType,
    bool? isScreenOn,
    int? updatedAt,
    double? confidence,
  }) {
    return LiveDeviceState(
      foregroundPackage: foregroundPackage ?? this.foregroundPackage,
      foregroundLabel: foregroundLabel ?? this.foregroundLabel,
      batteryLevel: batteryLevel ?? this.batteryLevel,
      isCharging: isCharging ?? this.isCharging,
      networkType: networkType ?? this.networkType,
      isScreenOn: isScreenOn ?? this.isScreenOn,
      updatedAt: updatedAt ?? this.updatedAt,
      confidence: confidence ?? this.confidence,
    );
  }

  /// Returns a summary suitable for agent prompts.
  Map<String, dynamic> toSummary() {
    return {
      'foregroundApp': foregroundLabel ?? foregroundPackage ?? 'unknown',
      'battery':
          '${(batteryLevel * 100).round()}%${isCharging ? ' (charging)' : ''}',
      'network': networkType,
      'screenOn': isScreenOn,
      'freshness': ContextConfidence.describeFreshness(updatedAt),
    };
  }

  @override
  String toString() =>
      'LiveDeviceState(fg=$foregroundPackage, battery=${batteryLevel * 100}%, net=$networkType)';
}

/// Tracks real-time device state changes.
///
/// Subscribes to platform streams (foreground app, battery, network, screen)
/// and maintains the current [LiveDeviceState] with confidence scores.
class LiveStateTracker {
  final LocalDatabase _db;

  /// The current device state.
  LiveDeviceState _state = LiveDeviceState.empty();

  /// Broadcast stream of state changes.
  final _stateController = StreamController<LiveDeviceState>.broadcast();

  Stream<LiveDeviceState> get stateStream => _stateController.stream;

  LiveStateTracker(this._db);

  /// Returns the current device state.
  LiveDeviceState get state => _state;

  /// Returns whether the state is fresh enough to use.
  bool get isFresh => _state.staleness != StalenessLevel.expired;

  /// Updates the foreground application.
  void updateForegroundApp(String? package, {String? label}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = _state.copyWith(
      foregroundPackage: package,
      foregroundLabel: label,
      updatedAt: now,
      confidence: 1.0,
    );
    _state = updated;
    _stateController.add(updated);
    _db.logContextEvent(
      eventType: 'foreground_app_change',
      packageName: package,
      details: {'label': label},
    );
  }

  /// Updates the battery state.
  void updateBattery({double? level, bool? isCharging}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = _state.copyWith(
      batteryLevel: level ?? _state.batteryLevel,
      isCharging: isCharging ?? _state.isCharging,
      updatedAt: now,
    );
    _state = updated;
    _stateController.add(updated);
  }

  /// Updates the network type.
  void updateNetwork(String type) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = _state.copyWith(
      networkType: type,
      updatedAt: now,
    );
    _state = updated;
    _stateController.add(updated);
    _db.logContextEvent(
      eventType: 'network_change',
      details: {'networkType': type},
    );
  }

  /// Updates the screen state.
  void updateScreenOn(bool isOn) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final updated = _state.copyWith(
      isScreenOn: isOn,
      updatedAt: now,
    );
    _state = updated;
    _stateController.add(updated);
  }

  /// Subscribes to a foreground app stream from the platform bridge.
  void subscribeToForegroundApp(Stream<String?> packageStream) {
    packageStream.listen((package) {
      updateForegroundApp(package);
    });
  }

  /// Subscribes to a battery stream from the platform bridge.
  void subscribeToBattery(Stream<Map<String, dynamic>> batteryStream) {
    batteryStream.listen((data) {
      updateBattery(
        level: data['level'] as double?,
        isCharging: data['charging'] as bool?,
      );
    });
  }

  /// Subscribes to a network stream from the platform bridge.
  void subscribeToNetwork(Stream<String> networkStream) {
    networkStream.listen((type) {
      updateNetwork(type);
    });
  }

  /// Returns a summary suitable for agent prompts.
  Map<String, dynamic> toSummary() {
    return _state.toSummary();
  }

  /// Disposes the stream controller.
  void dispose() {
    _stateController.close();
  }
}
