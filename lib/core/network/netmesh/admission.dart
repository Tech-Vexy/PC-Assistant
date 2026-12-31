// NetMesh — the SPEC §11.2 admission rules and the §11.5 capability
// gate (Dart port of ts/src/admission.ts, matching
// pkg/admission/admission.go).
//
// Two rules cover each other: the freshness window refuses an
// envelope more than five minutes old or in the future, and the
// replay cache refuses a repeated envelope id inside the window.
// An envelope that fails is an error, not a silent drop.
//
// test/admission_vectors.json pins the answers case for case.

import 'dart:typed_data';

import 'canonical.dart';
import 'identity.dart';

/// What the admission rules say about one envelope.
enum Verdict { ok, stale, future, replay }

/// What the signature rule says about one envelope.
enum SignatureVerdict { ok, missing, invalid }

/// The freshness window of SPEC §11.2, in milliseconds.
const int maxClockSkewMs = 5 * 60 * 1000;

/// How long the replay cache remembers an id, in milliseconds.
const int defaultRetentionMs = maxClockSkewMs;

/// The replay cache's capacity.
const int defaultMaxSize = 100000;

const String errStale = 'admission: stale timestamp';
const String errFuture = 'admission: future timestamp';
const String errReplay = 'admission: envelope id is a replay';
const String errMissingSignature = 'admission: missing signature';
const String errInvalidSignature = 'admission: invalid signature';
const String errNoCapability = 'admission: the peer holds no capability';

const String addressBroadcast = '<broadcast>';
const String addressRouter = '<router>';

/// Thrown when an envelope fails the admission rules.
class AdmissionError implements Exception {
  AdmissionError(this.verdict, this.message);

  final Verdict verdict;
  final String message;

  @override
  String toString() => message;
}

/// Thrown when an envelope's signature does not verify.
class SignatureError implements Exception {
  SignatureError(this.verdict, this.message);

  final SignatureVerdict verdict;
  final String message;

  @override
  String toString() => message;
}

/// The three fields of an envelope the admission rules look at.
class AdmissionEnvelope {
  AdmissionEnvelope({required this.type, required this.id, required this.ts});

  final String type;
  final String id;
  final String ts;
}

const String _typeHello = 'HELLO';

// RFC3339, strictly: the date and the time, an optional fraction of
// a second, and either "Z" or a numeric offset.
final RegExp _rfc3339Strict = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})[Tt](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(?:[Zz]|([+-])(\d{2}):(\d{2}))$',
);

/// Days since 1970-01-01 for a civil date (Howard Hinnant's
/// algorithm — the same one the other SDKs use).
int daysFromCivil(int y, int m, int d) {
  final yy = m <= 2 ? y - 1 : y;
  final era = (yy / 400).floor();
  final yoe = yy - era * 400;
  final mp = m > 2 ? m - 3 : m + 9;
  final doy = ((153 * mp + 2) / 5).floor() + d - 1;
  final doe = yoe * 365 + (yoe / 4).floor() - (yoe / 100).floor() + doy;
  return era * 146097 + doe - 719468;
}

/// The signature rule, at SPEC §11.1. HELLO envelopes are exempt:
/// the sender has not yet proved its identity.
Future<SignatureVerdict> checkSignature(EnvelopeLike env) async {
  if (env.type == _typeHello) return SignatureVerdict.ok;
  if ((env.signature ?? '').isEmpty) return SignatureVerdict.missing;
  final Uint8List pub;
  try {
    pub = publicKeyFromPeerId(env.from);
  } catch (_) {
    return SignatureVerdict.invalid;
  }
  return await verifyEnvelope(pub, env)
      ? SignatureVerdict.ok
      : SignatureVerdict.invalid;
}

/// The error a signature verdict turns into.
SignatureError signatureError(SignatureVerdict verdict) {
  switch (verdict) {
    case SignatureVerdict.missing:
      return SignatureError(verdict, errMissingSignature);
    case SignatureVerdict.invalid:
      return SignatureError(verdict, errInvalidSignature);
    case SignatureVerdict.ok:
      throw ArgumentError('"ok" is not a failure');
  }
}

/// Parses an RFC3339 timestamp into milliseconds since the epoch.
/// Strict on purpose: every SDK reads a timestamp the same way, or
/// refuses it.
int parseTimestamp(String ts) {
  final m = _rfc3339Strict.firstMatch(ts);
  if (m == null) {
    throw FormatException('admission: not an RFC3339 timestamp: "$ts"');
  }
  final year = int.parse(m.group(1)!);
  final month = int.parse(m.group(2)!);
  final day = int.parse(m.group(3)!);
  final hour = int.parse(m.group(4)!);
  final minute = int.parse(m.group(5)!);
  final second = int.parse(m.group(6)!);
  if (month < 1 || month > 12) {
    throw FormatException('admission: bad month in "$ts"');
  }
  if (day < 1 || day > 31) {
    throw FormatException('admission: bad day in "$ts"');
  }
  if (hour > 23) throw FormatException('admission: bad hour in "$ts"');
  if (minute > 59) throw FormatException('admission: bad minute in "$ts"');
  if (second > 59) throw FormatException('admission: bad second in "$ts"');

  var ms = daysFromCivil(year, month, day) * 86400000;
  ms += hour * 3600000 + minute * 60000 + second * 1000;
  if (m.group(7) != null) {
    ms += int.parse(m.group(7)!.substring(0, 3).padRight(3, '0'));
  }
  if (m.group(8) != null) {
    final offset =
        int.parse(m.group(9)!) * 3600000 + int.parse(m.group(10)!) * 60000;
    ms += m.group(8) == '-' ? offset : -offset;
  }
  return ms;
}

/// The freshness rule at a given moment. The window is symmetric and
/// inclusive: exactly `skewMs` old is still fresh.
Verdict checkFreshnessAt(String ts, int now, [int skewMs = maxClockSkewMs]) {
  final delta = now - parseTimestamp(ts);
  if (delta > skewMs) return Verdict.stale;
  if (-delta > skewMs) return Verdict.future;
  return Verdict.ok;
}

/// Rejects envelope ids seen within the retention window.
///
/// `checkAndAdd` returns true exactly once per (kind, id) within the
/// window. After the window the entry is forgotten. Capacity: expired
/// entries are swept first, then the oldest goes.
class ReplayCache {
  ReplayCache([
    this.retentionMs = defaultRetentionMs,
    this.maxSize = defaultMaxSize,
  ]);

  final int retentionMs;
  final int maxSize;
  final Map<String, int> _seen = {};
  int _hits = 0;
  int _misses = 0;

  /// Records (kind, id) and returns true if it is fresh.
  bool checkAndAdd(String kind, String id, [int? now]) {
    final at = now ?? DateTime.now().millisecondsSinceEpoch;
    if (kind.isEmpty || id.isEmpty) return false;
    final key = '$kind|$id';
    final ts = _seen[key];
    if (ts != null) {
      if (at - ts < retentionMs) {
        _hits++;
        return false; // replay
      }
      _misses++;
      _evict(at);
      _seen[key] = at;
      return true;
    }
    _misses++;
    _evict(at);
    _seen[key] = at;
    return true;
  }

  /// Whether (kind, id) is currently remembered. Does not mutate.
  bool has(String kind, String id, [int? now]) {
    final at = now ?? DateTime.now().millisecondsSinceEpoch;
    if (kind.isEmpty || id.isEmpty) return false;
    final ts = _seen['$kind|$id'];
    if (ts == null) return false;
    return at - ts < retentionMs;
  }

  /// The counters an operator watches.
  ({int replays, int fresh, int size}) stats() =>
      (replays: _hits, fresh: _misses, size: _seen.length);

  /// Clears the cache.
  void reset() {
    _seen.clear();
    _hits = 0;
    _misses = 0;
  }

  /// Enforces the size cap: expired entries first, then the oldest.
  void _evict(int now) {
    if (_seen.length < maxSize) return;
    _seen.removeWhere((_, ts) => now - ts >= retentionMs);
    if (_seen.length < maxSize) return;
    String? oldestKey;
    var oldest = 1 << 62;
    _seen.forEach((key, ts) {
      if (ts < oldest) {
        oldest = ts;
        oldestKey = key;
      }
    });
    if (oldestKey != null) _seen.remove(oldestKey);
  }
}

/// Applies both rules to one envelope. The freshness rule comes
/// first; the cache may be null.
Verdict check(AdmissionEnvelope env, [int? now, ReplayCache? cache]) {
  final at = now ?? DateTime.now().millisecondsSinceEpoch;
  final verdict = checkFreshnessAt(env.ts, at);
  if (verdict != Verdict.ok) return verdict;
  if (cache == null) return Verdict.ok;
  if (!cache.checkAndAdd(env.type, env.id, at)) return Verdict.replay;
  return Verdict.ok;
}

/// The error an envelope's verdict turns into.
AdmissionError admissionError(Verdict verdict) {
  switch (verdict) {
    case Verdict.stale:
      return AdmissionError(verdict, errStale);
    case Verdict.future:
      return AdmissionError(verdict, errFuture);
    case Verdict.replay:
      return AdmissionError(verdict, errReplay);
    case Verdict.ok:
      throw ArgumentError('"ok" is not a failure');
  }
}

/// Whether an envelope addressed to [to] is for [self]. An envelope
/// with no address is accepted; `<broadcast>` and `<router>` are for
/// everybody.
bool addressedToUs(String to, String self) =>
    to.isEmpty || to == self || to == addressBroadcast || to == addressRouter;

/// Enforces "must hold a capability" on gated envelope types
/// (SPEC §11.5). Disabled until [enable] is called.
class CapabilityGate {
  final Map<String, Set<String>> _peers = {};
  final Set<String> _gated = {};
  bool _enabled = false;

  void enable() => _enabled = true;
  void disable() => _enabled = false;
  bool isEnabled() => _enabled;

  /// Marks an envelope type as gated.
  void requireCapability(String envType) => _gated.add(envType);

  /// Whether an envelope type is gated.
  bool isGated(String envType) => _gated.contains(envType);

  /// Associates capability ids with a peer.
  void recordCapabilities(String peer, List<String> capIds) {
    final caps = _peers.putIfAbsent(peer, () => <String>{});
    caps.addAll(capIds);
  }

  /// Removes every capability recorded for a peer.
  void revokeCapabilities(String peer) => _peers.remove(peer);

  /// Whether the peer may send an envelope of this type.
  bool allow(String peer, String envType) {
    if (!_enabled) return true;
    if (!_gated.contains(envType)) return true;
    final caps = _peers[peer];
    if (caps == null) return false;
    return caps.isNotEmpty;
  }

  /// Whether the peer holds a specific capability id.
  bool hasCapability(String peer, String capId) =>
      _peers[peer]?.contains(capId) ?? false;

  /// How many peers have recorded capabilities. For monitoring.
  int peerCount() => _peers.length;
}
