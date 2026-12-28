// NetMesh — Envelope and length-prefixed frame I/O (Dart port of
// ts/src/envelope.ts).
//
// Wire format (SPEC §10): 4-byte big-endian uint32 length || that
// many bytes of JSON envelope. Max envelope 16 MiB.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'canonical.dart';
import 'identity.dart' show newRfc3339, randomBytes;

/// The minimal byte channel a frame is read from and written to.
/// Implemented by transports (SocketStream) and test pipes.
abstract class ByteChannel {
  /// Reads up to [n] bytes; null on EOF. May return fewer than [n].
  Future<Uint8List?> read(int n);

  /// Writes all of [b].
  Future<void> write(Uint8List b);
}

/// A NetMesh envelope (SPEC §9).
class Envelope implements EnvelopeLike {
  Envelope({
    required this.type,
    required this.version,
    required this.from,
    required this.to,
    required this.id,
    required this.ts,
    required this.payload,
    this.sessionId,
    this.ttl,
    this.appProtocol,
    this.appVersion,
    this.signature,
  });

  factory Envelope.fromJson(Map<String, dynamic> j) => Envelope(
        type: j['type'] as String? ?? '',
        version: j['version'] as String? ?? '',
        from: j['from'] as String? ?? '',
        to: j['to'] as String? ?? '',
        sessionId: j['sessionId'] as String?,
        id: j['id'] as String? ?? '',
        ts: j['ts'] as String? ?? '',
        ttl: j['ttl'] is num ? (j['ttl'] as num).toInt() : null,
        appProtocol: j['appProtocol'] as String?,
        appVersion: j['appVersion'] as String?,
        payload: j['payload'],
        signature: j['signature'] as String?,
      );

  @override
  final String type;
  @override
  final String version;
  @override
  final String from;
  @override
  final String to;
  @override
  final String? sessionId;
  @override
  final String id;
  @override
  final String ts;
  @override
  final int? ttl;
  @override
  final String? appProtocol;
  @override
  final String? appVersion;
  @override
  final Json payload;
  @override
  final String? signature;

  Map<String, dynamic> toJson() => {
        'type': type,
        'version': version,
        'from': from,
        'to': to,
        if (sessionId != null) 'sessionId': sessionId,
        'id': id,
        'ts': ts,
        if (ttl != null) 'ttl': ttl,
        if (appProtocol != null) 'appProtocol': appProtocol,
        if (appVersion != null) 'appVersion': appVersion,
        'payload': payload,
        'signature': signature ?? '',
      };

  /// A copy with replaced fields (used when sealing the payload).
  Envelope copyWith({Json? payload, String? signature}) => Envelope(
        type: type,
        version: version,
        from: from,
        to: to,
        sessionId: sessionId,
        id: id,
        ts: ts,
        ttl: ttl,
        appProtocol: appProtocol,
        appVersion: appVersion,
        payload: payload ?? this.payload,
        signature: signature ?? this.signature,
      );
}

/// Builds an envelope with a fresh id, timestamp and empty signature.
Envelope newEnvelope({
  required String type,
  required String from,
  required String to,
  required Json payload,
  String version = '1.0',
  String? sessionId,
  int? ttl,
  String? appProtocol,
  String? appVersion,
}) =>
    Envelope(
      type: type,
      version: version,
      from: from,
      to: to,
      sessionId: sessionId,
      id: newId(),
      ts: newRfc3339(),
      ttl: ttl,
      appProtocol: appProtocol,
      appVersion: appVersion,
      payload: payload,
      signature: '',
    );

/// A random RFC4122 v4 id.
String newId() {
  final b = randomBytes(16);
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String h(int i) => b[i].toRadixString(16).padLeft(2, '0');
  return '${h(0)}${h(1)}${h(2)}${h(3)}-${h(4)}${h(5)}-'
      '${h(6)}${h(7)}-${h(8)}${h(9)}-'
      '${h(10)}${h(11)}${h(12)}${h(13)}${h(14)}${h(15)}';
}

const int maxEnvelopeBytes = 16 * 1024 * 1024;

/// Writes a length-prefixed JSON frame.
Future<void> writeFrame(Envelope env, ByteChannel w) async {
  final bytes = Uint8List.fromList(utf8.encode(jsonEncode(env.toJson())));
  if (bytes.length > maxEnvelopeBytes) {
    throw ArgumentError('envelope too large: ${bytes.length} bytes (max 16 MiB)');
  }
  final len = ByteData(4)..setUint32(0, bytes.length);
  await w.write(len.buffer.asUint8List());
  await w.write(bytes);
}

/// Reads a length-prefixed JSON frame.
Future<Envelope> readFrame(ByteChannel r) async {
  final lenBytes = await _readN(r, 4);
  if (lenBytes == null) throw StateError('eof reading frame length');
  final len = ByteData.sublistView(lenBytes).getUint32(0);
  if (len > maxEnvelopeBytes) {
    throw FormatException('frame too large: $len bytes (max 16 MiB)');
  }
  final body = await _readN(r, len);
  if (body == null) throw StateError('eof: needed $len got 0');
  final json = jsonDecode(utf8.decode(body));
  if (json is! Map<String, dynamic>) {
    throw FormatException('frame body is not a JSON object');
  }
  return Envelope.fromJson(json);
}

/// Reads exactly [n] bytes, or null on EOF before any byte.
Future<Uint8List?> _readN(ByteChannel r, int n) async {
  final out = Uint8List(n);
  var off = 0;
  while (off < n) {
    final chunk = await r.read(n - off);
    if (chunk == null) {
      if (off == 0) return null;
      throw StateError('eof: needed $n got $off');
    }
    if (chunk.isEmpty) continue;
    final take = chunk.length > n - off ? n - off : chunk.length;
    out.setRange(off, off + take, chunk.sublist(0, take));
    off += take;
  }
  return out;
}
