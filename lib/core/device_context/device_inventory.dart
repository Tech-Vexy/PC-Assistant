import '../database/local_database.dart';
import 'context_confidence.dart';

/// Represents an installed application in the device inventory.
class DeviceInventoryEntry {
  final String packageName;
  final String label;
  final String? version;
  final String? category;
  final int installTime;
  final int lastSeen;
  final String source;
  final double confidence;
  final int lastRefreshed;

  const DeviceInventoryEntry({
    required this.packageName,
    required this.label,
    this.version,
    this.category,
    this.installTime = 0,
    this.lastSeen = 0,
    this.source = 'PackageManager',
    this.confidence = 1.0,
    this.lastRefreshed = 0,
  });

  factory DeviceInventoryEntry.fromDatabase(Map<String, dynamic> row) {
    return DeviceInventoryEntry(
      packageName: row['package_name'] as String,
      label: row['label'] as String,
      version: row['version'] as String?,
      category: row['category'] as String?,
      installTime: row['install_time'] as int? ?? 0,
      lastSeen: row['last_seen'] as int? ?? 0,
      source: row['source'] as String? ?? 'PackageManager',
      confidence: (row['confidence'] as num?)?.toDouble() ?? 1.0,
      lastRefreshed: row['last_refreshed'] as int? ?? 0,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'package_name': packageName,
      'label': label,
      'version': version,
      'category': category,
      'install_time': installTime,
      'last_seen': lastSeen,
      'source': source,
      'confidence': confidence,
      'last_refreshed': lastRefreshed,
    };
  }

  /// Returns a fresh confidence score based on last refresh time.
  double getFreshConfidence() {
    return ContextConfidence.computeConfidence(
      lastRefreshed,
      freshness: ContextConfidence.staticFreshness,
    );
  }

  /// Returns the staleness level for this entry.
  StalenessLevel get staleness {
    return ContextConfidence.getStalenessLevel(getFreshConfidence());
  }

  DeviceInventoryEntry copyWith({
    String? packageName,
    String? label,
    String? version,
    String? category,
    int? installTime,
    int? lastSeen,
    String? source,
    double? confidence,
    int? lastRefreshed,
  }) {
    return DeviceInventoryEntry(
      packageName: packageName ?? this.packageName,
      label: label ?? this.label,
      version: version ?? this.version,
      category: category ?? this.category,
      installTime: installTime ?? this.installTime,
      lastSeen: lastSeen ?? this.lastSeen,
      source: source ?? this.source,
      confidence: confidence ?? this.confidence,
      lastRefreshed: lastRefreshed ?? this.lastRefreshed,
    );
  }

  @override
  String toString() => 'DeviceInventoryEntry($packageName: $label)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DeviceInventoryEntry && packageName == other.packageName;

  @override
  int get hashCode => packageName.hashCode;
}

/// Manages the installed application inventory.
///
/// Loads apps from the platform bridge, persists to [LocalDatabase], and
/// provides fast in-memory queries with confidence scoring.
class DeviceInventory {
  final LocalDatabase _db;

  /// In-memory cache for fast queries.
  final Map<String, DeviceInventoryEntry> _cache = {};

  DeviceInventory(this._db);

  /// Whether the inventory has been populated at least once.
  bool get isPopulated => _cache.isNotEmpty;

  /// Returns the number of cached entries.
  int get length => _cache.length;

  /// Loads the full inventory from the database into the cache.
  void loadFromDatabase() {
    final rows = _db.getDeviceInventory();
    _cache.clear();
    for (final row in rows) {
      final entry = DeviceInventoryEntry.fromDatabase(row);
      _cache[entry.packageName] = entry;
    }
  }

  /// Saves or updates a single entry.
  void saveEntry(DeviceInventoryEntry entry) {
    _db.saveDeviceInventoryEntry(
      packageName: entry.packageName,
      label: entry.label,
      version: entry.version,
      category: entry.category,
      installTime: entry.installTime,
      source: entry.source,
      confidence: entry.confidence,
    );
    _cache[entry.packageName] = entry;
  }

  /// Bulk-saves entries from a list of maps (e.g., from AndroidBridge).
  void bulkSave(
    List<Map<String, dynamic>> apps, {
    String source = 'PackageManager',
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final app in apps) {
      final packageName =
          app['packageName'] as String? ?? app['package_name'] as String?;
      if (packageName == null) continue;

      final label =
          app['label'] as String? ?? app['appName'] as String? ?? packageName;
      final version =
          app['versionName'] as String? ?? app['version'] as String?;
      final category = app['category'] as String?;
      final installTime =
          (app['firstInstallTime'] as num? ?? app['install_time'] as num? ?? 0)
              .toInt();

      _db.saveDeviceInventoryEntry(
        packageName: packageName,
        label: label,
        version: version,
        category: category,
        installTime: installTime,
        source: source,
        confidence: 1.0,
      );

      _cache[packageName] = DeviceInventoryEntry(
        packageName: packageName,
        label: label,
        version: version,
        category: category,
        installTime: installTime,
        lastSeen: now,
        source: source,
        confidence: 1.0,
        lastRefreshed: now,
      );
    }
  }

  /// Removes entries that are no longer installed.
  void removeMissing(List<String> currentPackages) {
    final currentSet = currentPackages.toSet();
    final removed = _cache.keys.where((k) => !currentSet.contains(k)).toList();
    for (final pkg in removed) {
      _db.removeInventoryEntry(pkg);
      _cache.remove(pkg);
    }
  }

  /// Gets an entry by package name.
  DeviceInventoryEntry? getByPackage(String packageName) {
    return _cache[packageName];
  }

  /// Searches by label or package name (case-insensitive).
  List<DeviceInventoryEntry> search(String query) {
    if (query.isEmpty) return _cache.values.toList();
    final lower = query.toLowerCase();
    return _cache.values
        .where(
          (e) =>
              e.label.toLowerCase().contains(lower) ||
              e.packageName.toLowerCase().contains(lower),
        )
        .toList();
  }

  /// Finds an entry by label, preferring exact match.
  DeviceInventoryEntry? findByLabel(String label) {
    final lower = label.toLowerCase();
    // Exact match first
    final exact = _cache.values
        .where((e) => e.label.toLowerCase() == lower)
        .toList();
    if (exact.isNotEmpty) return exact.first;

    // Fuzzy match
    final fuzzy = _cache.values
        .where((e) => e.label.toLowerCase().contains(lower))
        .toList();
    if (fuzzy.isNotEmpty) return fuzzy.first;

    return null;
  }

  /// Returns all entries sorted by label.
  List<DeviceInventoryEntry> getAll() {
    final entries = _cache.values.toList();
    entries.sort(
      (a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()),
    );
    return entries;
  }

  /// Updates the last seen timestamp for a package.
  void updateLastSeen(String packageName) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _db.updateInventoryLastSeen(packageName);
    final entry = _cache[packageName];
    if (entry != null) {
      _cache[packageName] = entry.copyWith(lastSeen: now);
    }
  }

  /// Clears the cache and database inventory.
  void clear() {
    _db.clearDeviceInventory();
    _cache.clear();
  }

  /// Returns a summary map suitable for agent prompts.
  Map<String, dynamic> toSummary() {
    return {
      'totalApps': _cache.length,
      'lastRefreshed': _cache.values
          .map((e) => e.lastRefreshed)
          .fold<int>(0, (a, b) => a > b ? a : b),
      'topApps': _cache.values
          .take(20)
          .map((e) => {'package': e.packageName, 'label': e.label})
          .toList(),
    };
  }
}
