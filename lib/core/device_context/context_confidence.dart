import 'dart:math' as math;

/// Confidence scoring and freshness tracking for device context entries.
///
/// Every piece of device context has a confidence score (0.0–1.0) that decays
/// over time based on staleness thresholds. This prevents the agent from acting
/// on stale information.

/// How stale a context entry is considered.
enum StalenessLevel { fresh, acceptable, stale, expired }

/// Configuration for confidence decay and staleness thresholds.
class ContextConfidence {
  /// Maximum confidence for a freshly observed value.
  static const double maxConfidence = 1.0;

  /// Minimum confidence before an entry is considered expired.
  static const double minConfidence = 0.0;

  /// Threshold below which an entry is considered stale.
  static const double staleThreshold = 0.4;

  /// Threshold below which an entry is considered expired.
  static const double expiredThreshold = 0.1;

  /// Freshness window for static context (installed apps, capabilities).
  /// Static data is stable; decay is very slow.
  static const Duration staticFreshness = Duration(hours: 24);

  /// Freshness window for dynamic context (foreground app, battery, etc.).
  /// Dynamic data changes frequently; decay is fast.
  static const Duration dynamicFreshness = Duration(minutes: 5);

  /// Freshness window for learned context (usage patterns, preferences).
  /// Learned data is moderately stable.
  static const Duration learnedFreshness = Duration(hours: 1);

  /// Computes a confidence score based on how long ago a value was observed.
  ///
  /// [lastUpdated] is the timestamp in milliseconds since epoch.
  /// [freshness] defines the half-life for confidence decay.
  static double computeConfidence(int lastUpdated, {Duration? freshness}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final ageMs = now - lastUpdated;
    if (ageMs <= 0) return maxConfidence;

    final halfLife = freshness ?? dynamicFreshness;
    final halfLives = ageMs / halfLife.inMilliseconds;

    // Exponential decay: confidence = 0.5 ^ (age / halfLife)
    double confidence = 0.5;
    for (int i = 0; i < halfLives; i++) {
      confidence *= 0.5;
    }
    // Handle fractional half-lives
    final fraction = halfLives - halfLives.floor();
    confidence *= math.pow(0.5, fraction).toDouble();

    return confidence.clamp(minConfidence, maxConfidence);
  }

  /// Returns the staleness level for a given confidence score.
  static StalenessLevel getStalenessLevel(double confidence) {
    if (confidence >= staleThreshold) {
      return confidence >= 0.7
          ? StalenessLevel.fresh
          : StalenessLevel.acceptable;
    }
    return confidence >= expiredThreshold
        ? StalenessLevel.stale
        : StalenessLevel.expired;
  }

  /// Returns whether a context entry needs refreshing based on its age.
  static bool needsRefresh(int lastUpdated, {Duration? freshness}) {
    final confidence = computeConfidence(lastUpdated, freshness: freshness);
    return confidence < staleThreshold;
  }

  /// Returns a human-readable freshness description.
  static String describeFreshness(int lastUpdated, {Duration? freshness}) {
    final level = getStalenessLevel(
      computeConfidence(lastUpdated, freshness: freshness),
    );
    switch (level) {
      case StalenessLevel.fresh:
        return 'fresh';
      case StalenessLevel.acceptable:
        return 'acceptable';
      case StalenessLevel.stale:
        return 'stale';
      case StalenessLevel.expired:
        return 'expired';
    }
  }
}
