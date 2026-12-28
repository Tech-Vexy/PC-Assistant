// NetMesh — canonical JSON (Dart port of ts/src/canonical.ts,
// matching pkg/identity/canonical.go).
//
// Deterministic subset of JSON for signing:
//   - object keys sorted by codepoint
//   - UTF-8 strings, no whitespace
//   - numbers emitted as decimal with no exponent
//   - arrays preserve order
//   - string escaping matches Go's encoding/json with
//     SetEscapeHTML(false): <, > and & are NOT escaped; U+2028 and
//     U+2029 ARE escaped.
//
// The conformance vectors in vendor/netmesh/test/ pin the exact
// bytes every SDK must produce.

import 'dart:convert';
import 'dart:typed_data';

/// A JSON value: null, bool, num, String, List, or `Map<String, dynamic>`.
typedef Json = Object?;

// The lenient RFC3339 form normalizeTs accepts: an optional fraction
// and an optional "Z" or numeric offset ("+05:00" or "+0500").
final RegExp _normalizeRe = RegExp(
  r'^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:?\d{2})?$',
);

/// Normalizes a timestamp to exactly millisecond precision.
///
/// Go signs over "2006-01-02T15:04:05.000Z07:00" — always three
/// fractional digits. The wire format may carry fewer or more, so
/// the fraction is truncated/padded to three digits here.
String normalizeTs(String ts) {
  if (ts.isEmpty) return ts;
  final m = _normalizeRe.firstMatch(ts);
  if (m == null) return ts;
  final frac = (m.group(2) ?? '').substring(0, 3).padRight(3, '0');
  return '${m.group(1)}.$frac${m.group(3) ?? 'Z'}';
}

/// The canonical JSON string of [v].
String canonicalize(Json v) {
  if (v == null) return 'null';
  if (v is bool) return v ? 'true' : 'false';
  if (v is num) return canonicalNumber(v);
  if (v is String) return _escapeString(v);
  if (v is List) {
    return '[${v.map(canonicalize).join(',')}]';
  }
  if (v is Map) {
    final keys = v.keys.map((k) => k.toString()).toList()..sort();
    return '{${keys.map((k) => '${_escapeString(k)}:${canonicalize(v[k])}').join(',')}}';
  }
  throw ArgumentError('canonical: unsupported JSON value $v');
}

/// The canonical JSON bytes of [v] — UTF-8, no trailing newline.
Uint8List canonical(Json v) => Uint8List.fromList(utf8.encode(canonicalize(v)));

/// Canonical number: decimal, no exponent, no trailing fractional zeros.
String canonicalNumber(num n) {
  if (n is int) return '$n';
  final d = n.toDouble();
  if (d.isNaN) return 'null';
  if (d.isInfinite) return d > 0 ? 'Infinity' : '-Infinity';
  if (d == 0) return '0';
  if (d == d.truncateToDouble() && d.abs() < 1e15) {
    return d.truncate().toString();
  }
  var s = d.toString();
  if (s.contains('e') || s.contains('E')) {
    s = _expandExponent(s);
  }
  // Trim trailing fractional zeros, matching Go's big.Float 'f' format.
  if (s.contains('.')) {
    s = s.replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '');
  }
  return s == '' || s == '-0' ? '0' : s;
}

/// Expands a scientific-notation double ("1.5e-7") into plain decimal.
String _expandExponent(String s) {
  final m = RegExp(r'^([+-]?\d+(?:\.\d+)?)[eE]([+-]?\d+)$').firstMatch(s);
  if (m == null) return s;
  final mantissa = m.group(1)!;
  final exp = int.parse(m.group(2)!);
  final neg = mantissa.startsWith('-');
  final digits = mantissa.replaceAll(RegExp(r'^[+-]'), '').replaceAll('.', '');
  final dot = mantissa.contains('.')
      ? mantissa.indexOf('.') - (neg ? 1 : 0)
      : digits.length;
  final point = dot + exp;
  String out;
  if (point <= 0) {
    out = '0.${'0' * (-point)}$digits';
  } else if (point >= digits.length) {
    out = digits + '0' * (point - digits.length);
  } else {
    out = '${digits.substring(0, point)}.${digits.substring(point)}';
  }
  return (neg ? '-' : '') + out;
}

/// Escapes a string the way Go's encoding/json does with
/// SetEscapeHTML(false).
String _escapeString(String s) {
  final b = StringBuffer('"');
  for (var i = 0; i < s.length; i++) {
    final code = s.codeUnitAt(i);
    // Lone surrogates become U+FFFD, as Go's encoder does for
    // invalid UTF-8.
    if (code >= 0xD800 && code <= 0xDFFF) {
      b.write('\uFFFD');
      continue;
    }
    switch (code) {
      case 0x22:
        b.write('\\"');
      case 0x5C:
        b.write('\\\\');
      case 0x08:
        b.write('\\b');
      case 0x09:
        b.write('\\t');
      case 0x0A:
        b.write('\\n');
      case 0x0C:
        b.write('\\f');
      case 0x0D:
        b.write('\\r');
      case 0x2028:
        b.write('\\u2028');
      case 0x2029:
        b.write('\\u2029');
      default:
        if (code < 0x20) {
          b.write('\\u${code.toRadixString(16).padLeft(4, '0')}');
        } else {
          b.writeCharCode(code);
        }
    }
  }
  b.write('"');
  return b.toString();
}

/// The canonical form used for envelope signing: signature is "" and
/// optional fields are included only when non-empty.
Map<String, Json> canonicalizeEnvelope(EnvelopeLike env) {
  final obj = <String, Json>{
    'type': env.type,
    'version': env.version,
    'from': env.from,
    'to': env.to,
    'sessionId': env.sessionId ?? '',
    'id': env.id,
    'ts': normalizeTs(env.ts),
    'payload': env.payload,
    'signature': '',
  };
  if (env.ttl != null && env.ttl! > 0) obj['ttl'] = env.ttl;
  if (env.appProtocol != null && env.appProtocol!.isNotEmpty) {
    obj['appProtocol'] = env.appProtocol;
  }
  if (env.appVersion != null && env.appVersion!.isNotEmpty) {
    obj['appVersion'] = env.appVersion;
  }
  return obj;
}

/// The bytes an envelope signature covers.
Uint8List signBytes(EnvelopeLike env) => canonical(canonicalizeEnvelope(env));

/// The subset of Envelope the canonicalizer needs.
abstract class EnvelopeLike {
  String get type;
  String get version;
  String get from;
  String get to;
  String? get sessionId;
  String get id;
  String get ts;
  int? get ttl;
  String? get appProtocol;
  String? get appVersion;
  Json get payload;
  String? get signature;
}
