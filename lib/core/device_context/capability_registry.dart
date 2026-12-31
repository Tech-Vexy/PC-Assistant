import 'dart:convert';

import '../database/local_database.dart';

/// Security classification for a capability.
enum SecurityClass { safe, confirmation, blocked }

/// Represents a capability the assistant can perform.
class CapabilityEntry {
  final String id;
  final String description;
  final String executor;
  final List<String> requiredPermissions;
  final SecurityClass securityClass;
  final bool isAvailable;
  final Map<String, dynamic> metadata;

  const CapabilityEntry({
    required this.id,
    required this.description,
    required this.executor,
    this.requiredPermissions = const [],
    this.securityClass = SecurityClass.safe,
    this.isAvailable = true,
    this.metadata = const {},
  });

  factory CapabilityEntry.fromDatabase(Map<String, dynamic> row) {
    final permsJson = row['required_permissions_json'] as String? ?? '[]';
    List<String> perms;
    try {
      perms = (jsonDecode(permsJson) as List).cast<String>();
    } catch (_) {
      perms = [];
    }

    final metaJson = row['metadata_json'] as String? ?? '{}';
    Map<String, dynamic> meta;
    try {
      meta = jsonDecode(metaJson) as Map<String, dynamic>;
    } catch (_) {
      meta = {};
    }

    String secClassStr = row['security_class'] as String? ?? 'safe';
    SecurityClass secClass;
    switch (secClassStr) {
      case 'confirmation':
        secClass = SecurityClass.confirmation;
      case 'blocked':
        secClass = SecurityClass.blocked;
      default:
        secClass = SecurityClass.safe;
    }

    return CapabilityEntry(
      id: row['capability_id'] as String,
      description: row['description'] as String? ?? '',
      executor: row['executor'] as String? ?? 'native_api',
      requiredPermissions: perms,
      securityClass: secClass,
      isAvailable: (row['is_available'] as int?) == 1,
      metadata: meta,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'capability_id': id,
      'description': description,
      'executor': executor,
      'required_permissions_json': jsonEncode(requiredPermissions),
      'security_class': securityClass.name,
      'is_available': isAvailable,
      'metadata_json': jsonEncode(metadata),
    };
  }

  CapabilityEntry copyWith({
    String? id,
    String? description,
    String? executor,
    List<String>? requiredPermissions,
    SecurityClass? securityClass,
    bool? isAvailable,
    Map<String, dynamic>? metadata,
  }) {
    return CapabilityEntry(
      id: id ?? this.id,
      description: description ?? this.description,
      executor: executor ?? this.executor,
      requiredPermissions: requiredPermissions ?? this.requiredPermissions,
      securityClass: securityClass ?? this.securityClass,
      isAvailable: isAvailable ?? this.isAvailable,
      metadata: metadata ?? this.metadata,
    );
  }

  @override
  String toString() => 'CapabilityEntry($id: $description)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is CapabilityEntry && id == other.id;

  @override
  int get hashCode => id.hashCode;
}

/// Manages the catalog of available operations.
///
/// Discovers capabilities from platform-specific sources and provides
/// capability-based lookups rather than package-name-based lookups.
class CapabilityRegistry {
  final LocalDatabase _db;

  /// In-memory cache for fast queries.
  final Map<String, CapabilityEntry> _cache = {};

  CapabilityRegistry(this._db);

  /// Whether the registry has been populated.
  bool get isPopulated => _cache.isNotEmpty;

  /// Returns the number of cached capabilities.
  int get length => _cache.length;

  /// Loads all capabilities from the database into the cache.
  void loadFromDatabase() {
    final rows = _db.listCapabilities();
    _cache.clear();
    for (final row in rows) {
      final entry = CapabilityEntry.fromDatabase(row);
      _cache[entry.id] = entry;
    }
  }

  /// Saves or updates a single capability.
  void saveCapability(CapabilityEntry entry) {
    _db.saveCapability(
      capabilityId: entry.id,
      description: entry.description,
      executor: entry.executor,
      requiredPermissions: entry.requiredPermissions,
      securityClass: entry.securityClass.name,
      isAvailable: entry.isAvailable,
      metadata: entry.metadata,
    );
    _cache[entry.id] = entry;
  }

  /// Discovers and registers platform-specific capabilities.
  void discoverCapabilities({String platform = 'android'}) {
    switch (platform.toLowerCase()) {
      case 'android':
        _discoverAndroidCapabilities();
        break;
      case 'linux':
      case 'windows':
      case 'macos':
        _discoverDesktopCapabilities();
        break;
      default:
        _discoverCommonCapabilities();
    }
  }

  void _discoverAndroidCapabilities() {
    _discoverCommonCapabilities();

    // Android-specific capabilities
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.set_ringer_mode',
        description: 'Set the device ringer mode (silent, vibrate, normal)',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.flashlight.toggle',
        description: 'Toggle the device flashlight',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.alarm.set',
        description: 'Set a device alarm',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.timer.set',
        description: 'Set a device timer',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.calendar.create_event',
        description: 'Create a calendar event',
        executor: 'native_api',
        requiredPermissions: ['CALENDAR'],
        securityClass: SecurityClass.confirmation,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.share',
        description: 'Share content via Android share sheet',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'app.launch',
        description: 'Launch an installed application by package name',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'app.list_installed',
        description: 'List all installed applications',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
  }

  void _discoverDesktopCapabilities() {
    _discoverCommonCapabilities();

    // Desktop-specific capabilities
    _registerIfNew(
      const CapabilityEntry(
        id: 'desktop.file.open',
        description: 'Open a file with the default application',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'desktop.file.search',
        description: 'Search for files on the filesystem',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'desktop.window.list',
        description: 'List open windows',
        executor: 'computer_use',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'desktop.window.focus',
        description: 'Focus a specific window',
        executor: 'computer_use',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'desktop.screenshot',
        description: 'Take a screenshot of the current screen',
        executor: 'computer_use',
        securityClass: SecurityClass.confirmation,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'desktop.keyboard.type',
        description: 'Type text using synthetic keyboard input',
        executor: 'computer_use',
        securityClass: SecurityClass.confirmation,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'desktop.mouse.click',
        description: 'Click at a specific screen coordinate',
        executor: 'computer_use',
        securityClass: SecurityClass.confirmation,
      ),
    );
  }

  void _discoverCommonCapabilities() {
    // Common capabilities available on all platforms
    _registerIfNew(
      const CapabilityEntry(
        id: 'bluetooth.enable',
        description: 'Enable Bluetooth',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'bluetooth.disable',
        description: 'Disable Bluetooth',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'bluetooth.get_state',
        description: 'Get the current Bluetooth state',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'wifi.enable',
        description: 'Enable Wi-Fi',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'wifi.disable',
        description: 'Disable Wi-Fi',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'wifi.get_state',
        description: 'Get the current Wi-Fi state',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'clipboard.get',
        description: 'Get the current clipboard content',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'clipboard.set',
        description: 'Set the clipboard content',
        executor: 'native_api',
        securityClass: SecurityClass.confirmation,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'volume.get',
        description: 'Get the current audio volume',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'volume.set',
        description: 'Set the audio volume',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'brightness.get',
        description: 'Get the current screen brightness',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'brightness.set',
        description: 'Set the screen brightness',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'media.play',
        description: 'Play media',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'media.pause',
        description: 'Pause media playback',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'media.next',
        description: 'Skip to the next media track',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'media.previous',
        description: 'Go back to the previous media track',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'url.open',
        description: 'Open a URL in the default browser',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'settings.open',
        description: 'Open system settings',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.get_battery',
        description: 'Get the current battery level and status',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.get_network',
        description: 'Get the current network details',
        executor: 'native_api',
        securityClass: SecurityClass.safe,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'device.lock_screen',
        description: 'Lock the device screen',
        executor: 'native_api',
        securityClass: SecurityClass.confirmation,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'file.delete',
        description: 'Delete a file from the filesystem',
        executor: 'native_api',
        securityClass: SecurityClass.confirmation,
      ),
    );
    _registerIfNew(
      const CapabilityEntry(
        id: 'shell.execute',
        description: 'Execute a shell command',
        executor: 'native_api',
        securityClass: SecurityClass.blocked,
      ),
    );
  }

  void _registerIfNew(CapabilityEntry entry) {
    if (!_cache.containsKey(entry.id)) {
      saveCapability(entry);
    }
  }

  /// Gets a capability by ID.
  CapabilityEntry? getById(String id) {
    return _cache[id];
  }

  /// Searches capabilities by ID or description.
  List<CapabilityEntry> search(String query) {
    if (query.isEmpty) return _cache.values.toList();
    final lower = query.toLowerCase();
    return _cache.values
        .where(
          (e) =>
              e.id.toLowerCase().contains(lower) ||
              e.description.toLowerCase().contains(lower),
        )
        .toList();
  }

  /// Returns all available capabilities.
  List<CapabilityEntry> getAvailable() {
    return _cache.values.where((e) => e.isAvailable).toList();
  }

  /// Returns all capabilities filtered by executor type.
  List<CapabilityEntry> getByExecutor(String executor) {
    return _cache.values.where((e) => e.executor == executor).toList();
  }

  /// Returns all capabilities filtered by security class.
  List<CapabilityEntry> getBySecurityClass(SecurityClass securityClass) {
    return _cache.values
        .where((e) => e.securityClass == securityClass)
        .toList();
  }

  /// Updates capability availability.
  void updateAvailability(String id, bool isAvailable) {
    _db.updateCapabilityAvailability(id, isAvailable);
    final entry = _cache[id];
    if (entry != null) {
      _cache[id] = entry.copyWith(isAvailable: isAvailable);
    }
  }

  /// Clears the cache and database.
  void clear() {
    _cache.clear();
  }

  /// Returns a summary suitable for agent prompts.
  Map<String, dynamic> toSummary() {
    final available = getAvailable();
    return {
      'totalCapabilities': _cache.length,
      'availableCapabilities': available.length,
      'executors': _cache.values.map((e) => e.executor).toSet().toList(),
      'capabilities': available
          .map(
            (e) => {
              'id': e.id,
              'description': e.description,
              'executor': e.executor,
            },
          )
          .toList(),
    };
  }
}
