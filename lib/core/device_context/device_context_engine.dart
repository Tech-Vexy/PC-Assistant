import 'dart:async';

import '../database/local_database.dart';
import 'device_inventory.dart';
import 'live_state.dart';
import 'capability_registry.dart';

/// Main orchestrator for the Device Context Engine.
///
/// Composes [DeviceInventory], [LiveStateTracker], and [CapabilityRegistry]
/// into a unified service that provides fast queries about the device's
/// current state, installed applications, and available capabilities.
class DeviceContextEngine {
  final LocalDatabase _db;

  late final DeviceInventory inventory;
  late final LiveStateTracker liveState;
  late final CapabilityRegistry capabilities;

  /// Broadcast stream of major context changes.
  final _contextController =
      StreamController<Map<String, dynamic>>.broadcast();

  Stream<Map<String, dynamic>> get contextStream => _contextController.stream;

  /// Whether the engine has been initialized.
  bool get isInitialized => _initialized;
  bool _initialized = false;

  DeviceContextEngine(this._db) {
    inventory = DeviceInventory(_db);
    liveState = LiveStateTracker(_db);
    capabilities = CapabilityRegistry(_db);
  }

  /// Initializes the engine by loading cached data from the database.
  Future<void> initialize({String platform = 'android'}) async {
    // Load inventory from database
    inventory.loadFromDatabase();

    // Load capabilities from database
    capabilities.loadFromDatabase();

    // If capabilities are empty, discover them
    if (!capabilities.isPopulated) {
      capabilities.discoverCapabilities(platform: platform);
    }

    _initialized = true;

    _contextController.add({
      'event': 'initialized',
      'inventorySize': inventory.length,
      'capabilitiesSize': capabilities.length,
    });
  }

  /// Refreshes the inventory from a platform source.
  ///
  /// [apps] is a list of maps with keys like 'packageName', 'label', etc.
  Future<void> refreshInventory(
    List<Map<String, dynamic>> apps, {
    String source = 'PackageManager',
  }) async {
    final currentPackages = apps
        .map((e) => e['packageName'] as String? ?? e['package_name'] as String?)
        .whereType<String>()
        .toList();

    // Remove apps that are no longer installed
    inventory.removeMissing(currentPackages);

    // Bulk save the current apps
    inventory.bulkSave(apps, source: source);

    _contextController.add({
      'event': 'inventory_refreshed',
      'count': inventory.length,
      'source': source,
    });
  }

  /// Updates the foreground application.
  void updateForegroundApp(String? package, {String? label}) {
    liveState.updateForegroundApp(package, label: label);
    if (package != null) {
      inventory.updateLastSeen(package);
    }
  }

  /// Updates the battery state.
  void updateBattery({double? level, bool? isCharging}) {
    liveState.updateBattery(level: level, isCharging: isCharging);
  }

  /// Updates the network type.
  void updateNetwork(String type) {
    liveState.updateNetwork(type);
  }

  /// Updates the screen state.
  void updateScreenOn(bool isOn) {
    liveState.updateScreenOn(isOn);
  }

  /// Subscribes to a foreground app stream from the platform bridge.
  void subscribeToForegroundApp(Stream<String?> packageStream) {
    liveState.subscribeToForegroundApp(packageStream);
  }

  /// Subscribes to a battery stream from the platform bridge.
  void subscribeToBattery(Stream<Map<String, dynamic>> batteryStream) {
    liveState.subscribeToBattery(batteryStream);
  }

  /// Subscribes to a network stream from the platform bridge.
  void subscribeToNetwork(Stream<String> networkStream) {
    liveState.subscribeToNetwork(networkStream);
  }

  // ── Unified Query API ──────────────────────────────────────────────────

  /// Gets the current live device state.
  LiveDeviceState getDeviceState() {
    return liveState.state;
  }

  /// Searches the inventory by label or package name.
  List<DeviceInventoryEntry> searchInventory(String query) {
    return inventory.search(query);
  }

  /// Finds an app by label.
  DeviceInventoryEntry? findAppByLabel(String label) {
    return inventory.findByLabel(label);
  }

  /// Gets an app by package name.
  DeviceInventoryEntry? getAppByPackage(String packageName) {
    return inventory.getByPackage(packageName);
  }

  /// Returns all installed apps.
  List<DeviceInventoryEntry> getAllApps() {
    return inventory.getAll();
  }

  /// Gets a capability by ID.
  CapabilityEntry? getCapability(String id) {
    return capabilities.getById(id);
  }

  /// Searches capabilities.
  List<CapabilityEntry> searchCapabilities(String query) {
    return capabilities.search(query);
  }

  /// Returns all available capabilities.
  List<CapabilityEntry> getAvailableCapabilities() {
    return capabilities.getAvailable();
  }

  /// Returns a complete context snapshot for agent prompts.
  Map<String, dynamic> getContextSnapshot() {
    return {
      'inventory': inventory.toSummary(),
      'liveState': liveState.toSummary(),
      'capabilities': capabilities.toSummary(),
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    };
  }

  /// Prunes old context events to prevent database growth.
  void pruneOldEvents({int limit = 1000}) {
    _db.pruneOldContextEvents(limit: limit);
  }

  /// Disposes all resources.
  void dispose() {
    liveState.dispose();
    _contextController.close();
  }
}
