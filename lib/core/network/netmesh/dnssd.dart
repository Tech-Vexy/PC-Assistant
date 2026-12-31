// NetMesh — DNS-SD wire codec (Dart port of ts/src/mdns.ts).
//
// RFC 6762 (Multicast DNS) and RFC 6763 (DNS-SD) as those documents
// describe: probe before use, announce twice, defend owned names,
// lexicographic tiebreak, cache-flush bit on unique records,
// goodbye on shutdown. No name compression on the way out; the
// responder reads foreign compression on the way in.
//
// The record layout is deliberately boring: PTR, SRV, TXT, A — in
// that order — and no question in a response.
//
// test/mdns_vectors.json pins the packets byte for byte.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The DNS-SD service type NetMesh agents advertise.
const String serviceType = '_netmesh._tcp';

/// The mDNS domain.
const String domain = 'local.';

/// The service type with the domain, as it appears in a query.
const String fullServiceType = '$serviceType.$domain';

/// The multicast group every responder joins.
const String multicastGroup = '224.0.0.251';

/// The mDNS port.
const int multicastPort = 5353;

/// The wire-format version an agent advertises in its TXT records.
const String protocolVersion = '1.3';

/// What an agent advertises when it is not told otherwise.
const String defaultTransports = 'tcp+tls,quic';

/// The TTL of the records that may change (RFC 6762 §10: 75 min).
const int ttlSeconds = 4500;

/// The TTL of the SRV record and the address records (120 s).
const int srvTtlSeconds = 120;
const int hostTtlSeconds = 120;

/// The longest a TXT record may be.
const int maxTxtLength = 255;

const int typeA = 1;
const int typePtr = 12;
const int typeTxt = 16;
const int typeSrv = 33;
const int typeAny = 255;

const int classInet = 1;

/// The cache-flush bit (RFC 6762 §10.2).
const int cacheFlushBit = 0x8000;

/// The unicast-response bit (RFC 6762 §5.4).
const int unicastResponseBit = 0x8000;

/// The flags of a response: QR and AA.
const int responseFlags = 0x8400;

/// The longest a DNS label may be.
const int maxLabelLength = 63;

String _shortPeerId(String peerId) =>
    peerId.length > 8 ? peerId.substring(0, 8) : peerId;

/// The DNS-SD instance name for a peer.
String instanceName(String peerId) => 'netmesh-${_shortPeerId(peerId)}';

/// The host name a peer's address is published under.
String hostName(String peerId) => 'netmesh-${_shortPeerId(peerId)}.$domain';

/// The instance name with the service type and the domain.
String instanceFullName(String peerId) =>
    '${instanceName(peerId)}.$fullServiceType';

/// The TXT records an agent advertises, in the pinned order.
List<String> txtRecords(
  String peerId, [
  List<String> capabilities = const [],
  List<String> protocols = const [],
]) {
  final out = <String>[
    'peerId=$peerId',
    'v=$protocolVersion',
    'proto=$defaultTransports',
  ];
  if (capabilities.isNotEmpty) out.add('caps=${capabilities.join(',')}');
  if (protocols.isNotEmpty) out.add('protos=${protocols.join(',')}');
  return out.map((r) => _truncate(r, maxTxtLength)).toList();
}

String _truncate(String value, int limit) {
  final raw = utf8.encode(value);
  if (raw.length <= limit) return value;
  // Truncate on a UTF-8 boundary.
  var end = limit;
  while (end > 0 && (raw[end] & 0xc0) == 0x80) {
    end--;
  }
  return utf8.decode(raw.sublist(0, end), allowMalformed: true);
}

/// Pulls a value out of a TXT record list.
(String, bool) parseTxt(List<String> txt, String key) {
  final prefix = '$key=';
  for (final line in txt) {
    if (line.startsWith(prefix)) return (line.substring(prefix.length), true);
  }
  return ('', false);
}

/// Splits a comma-separated TXT value.
List<String> splitList(String value) =>
    value.split(',').map((p) => p.trim()).where((p) => p.isNotEmpty).toList();

/// The record layout of an answer, as a human reads it.
List<String> answerRecords(
  String peerId,
  int port,
  String address, [
  List<String> capabilities = const [],
  List<String> protocols = const [],
]) {
  final quoted = txtRecords(peerId, capabilities, protocols).map((t) => '"$t"');
  return [
    'PTR $fullServiceType -> ${instanceFullName(peerId)}',
    'SRV ${instanceFullName(peerId)} -> $port ${hostName(peerId)}',
    'TXT ${instanceFullName(peerId)} -> [${quoted.join(',')}]',
    'A ${hostName(peerId)} -> $address',
  ];
}

// ----- the record model ----------------------------------------------------

/// One DNS resource record. rdata is the raw wire bytes — the
/// tiebreak compares rdata byte for byte.
class DnsRecord {
  DnsRecord({
    required this.name,
    required this.rtype,
    required this.rclass,
    required this.ttl,
    required this.rdata,
  });

  /// The record's owner name, with its trailing dot.
  final String name;
  final int rtype;

  /// The record class, possibly with the cache-flush bit.
  final int rclass;

  /// Time to live, in seconds.
  final int ttl;

  /// The record's data, exactly as it goes on the wire.
  final Uint8List rdata;
}

/// The class with the cache-flush bit masked off.
int serviceClass(DnsRecord record) => record.rclass & ~cacheFlushBit;

/// Whether the cache-flush bit is set on this record.
bool isFlush(DnsRecord record) => (record.rclass & cacheFlushBit) != 0;

/// What a responder advertises.
class DnsService {
  DnsService({
    required this.peerId,
    required this.instance,
    required this.host,
    required this.port,
    required this.address,
    this.capabilities = const [],
    this.protocols = const [],
  });

  /// This agent's identity.
  final String peerId;

  /// The DNS-SD instance name: "netmesh-039fb81d".
  final String instance;

  /// The host name the SRV record points at.
  final String host;

  /// The port a finder should dial.
  final int port;

  /// The address this service is published under.
  String address;

  /// What this agent says it can do.
  final List<String> capabilities;

  /// What this agent says it speaks.
  final List<String> protocols;
}

/// The service a peer advertises under its own peer id.
DnsService defaultService(
  String peerId,
  int port,
  String address, [
  List<String> capabilities = const [],
  List<String> protocols = const [],
]) => DnsService(
  peerId: peerId,
  instance: instanceName(peerId),
  host: hostName(peerId),
  port: port,
  address: address,
  capabilities: capabilities,
  protocols: protocols,
);

/// The service with a new instance name, for a responder that has
/// lost a name conflict (RFC 6762 §9: append " (n)").
DnsService renamed(DnsService service, int n) {
  final instance = '${service.instance} ($n)';
  return DnsService(
    peerId: service.peerId,
    instance: instance,
    host: '$instance.$domain',
    port: service.port,
    address: service.address,
    capabilities: service.capabilities,
    protocols: service.protocols,
  );
}

/// The instance name with the service type and the domain.
String serviceInstanceFullName(DnsService service) =>
    '${service.instance}.$fullServiceType';

/// The four records a service advertises. The PTR is shared (no
/// cache-flush bit); SRV, TXT and A are unique (flush bit set).
List<DnsRecord> serviceRecords(DnsService service) {
  final instance = serviceInstanceFullName(service);
  return [
    DnsRecord(
      name: fullServiceType,
      rtype: typePtr,
      rclass: classInet,
      ttl: ttlSeconds,
      rdata: encodeName(instance),
    ),
    DnsRecord(
      name: instance,
      rtype: typeSrv,
      rclass: classInet | cacheFlushBit,
      ttl: srvTtlSeconds,
      rdata: srvRData(service.port, service.host),
    ),
    DnsRecord(
      name: instance,
      rtype: typeTxt,
      rclass: classInet | cacheFlushBit,
      ttl: ttlSeconds,
      rdata: encodeTxt(
        txtRecords(service.peerId, service.capabilities, service.protocols),
      ),
    ),
    DnsRecord(
      name: service.host,
      rtype: typeA,
      rclass: classInet | cacheFlushBit,
      ttl: hostTtlSeconds,
      rdata: addressToBytes(service.address),
    ),
  ];
}

/// The records whose owner name is the given name. The PTR is not in
/// the set: it is shared, so it is not probed for or defended.
List<DnsRecord> uniqueRecords(DnsService service, String name) =>
    serviceRecords(service)
        .where((r) => r.name == name && r.rtype != typePtr)
        .toList();

// ----- the wire format ------------------------------------------------------

/// Encodes a DNS name into its wire form.
Uint8List encodeName(String name) {
  final parts = <int>[];
  for (final label in name.split('.')) {
    if (label.isEmpty) continue;
    final raw = utf8.encode(label);
    final take = raw.length > maxLabelLength ? maxLabelLength : raw.length;
    parts.add(take);
    parts.addAll(raw.sublist(0, take));
  }
  parts.add(0);
  return Uint8List.fromList(parts);
}

/// Reads a name out of a DNS message. Name compression is refused:
/// the contract does not use it.
({String name, int off}) decodeName(Uint8List msg, int off) {
  final labels = <String>[];
  for (;;) {
    if (off >= msg.length) {
      throw FormatException('dnssd: the name runs off the end');
    }
    final length = msg[off];
    if (length == 0) {
      off += 1;
      break;
    }
    if ((length & 0xc0) != 0) {
      throw FormatException('dnssd: name compression is not supported');
    }
    if (length > maxLabelLength) {
      throw FormatException('dnssd: a label of $length bytes is too long');
    }
    off += 1;
    if (off + length > msg.length) {
      throw FormatException('dnssd: the name runs off the end');
    }
    labels.add(utf8.decode(msg.sublist(off, off + length)));
    off += length;
  }
  return (name: '${labels.join('.')}.', off: off);
}

/// Reads a name out of a DNS message, following compression pointers.
/// A responder has to read what a foreign implementation sent.
({String name, int off}) decodeNameAny(Uint8List msg, int off) {
  final labels = <String>[];
  var hops = 0;
  for (;;) {
    if (off >= msg.length) {
      throw FormatException('dnssd: the name runs off the end');
    }
    final length = msg[off];
    if (length == 0) {
      off += 1;
      break;
    }
    if ((length & 0xc0) == 0xc0) {
      if (off + 1 >= msg.length) {
        throw FormatException('dnssd: a compression pointer runs off the end');
      }
      final ptr = ((msg[off] << 8) | msg[off + 1]) & 0x3fff;
      hops += 1;
      if (hops > 16) {
        throw FormatException('dnssd: too many compression pointers');
      }
      if (ptr >= msg.length) {
        throw FormatException('dnssd: a compression pointer points outside');
      }
      final decoded = decodeNameAny(msg, ptr);
      labels.add(decoded.name.replaceAll(RegExp(r'\.$'), ''));
      off += 2;
      return (name: '${labels.join('.')}.', off: off);
    }
    if ((length & 0xc0) != 0) {
      throw FormatException(
        'dnssd: unknown label type 0x${length.toRadixString(16)}',
      );
    }
    if (length > maxLabelLength) {
      throw FormatException('dnssd: a label of $length bytes is too long');
    }
    off += 1;
    if (off + length > msg.length) {
      throw FormatException('dnssd: the name runs off the end');
    }
    labels.add(utf8.decode(msg.sublist(off, off + length)));
    off += length;
  }
  return (name: '${labels.join('.')}.', off: off);
}

/// Encodes a list of TXT records into one TXT record's data.
Uint8List encodeTxt(List<String> records) {
  final parts = <int>[];
  for (final record in records) {
    final raw = utf8.encode(record);
    final take = raw.length > 255 ? 255 : raw.length;
    parts.add(take);
    parts.addAll(raw.sublist(0, take));
  }
  return Uint8List.fromList(parts);
}

/// Decodes a TXT record's data back into its list of strings
/// (RFC 6763 §6.1).
List<String> decodeTxt(Uint8List rdata) {
  final out = <String>[];
  var off = 0;
  while (off < rdata.length) {
    final length = rdata[off];
    off += 1;
    if (length == 0) continue;
    if (off + length > rdata.length) break;
    out.add(utf8.decode(rdata.sublist(off, off + length)));
    off += length;
  }
  return out;
}

/// The rdata of an SRV record: priority, weight, port, target.
Uint8List srvRData(int port, String target) {
  final head = ByteData(6)
    ..setUint16(0, 0) // priority
    ..setUint16(2, 0) // weight
    ..setUint16(4, port);
  final out = Uint8List(6 + encodeName(target).length);
  out.setRange(0, 6, head.buffer.asUint8List());
  out.setRange(6, out.length, encodeName(target));
  return out;
}

/// Writes one resource record.
Uint8List encodeRecord(DnsRecord record) {
  final head = ByteData(10)
    ..setUint16(0, record.rtype)
    ..setUint16(2, record.rclass)
    ..setUint32(4, record.ttl)
    ..setUint16(8, record.rdata.length);
  final nameBytes = encodeName(record.name);
  final out = Uint8List(nameBytes.length + 10 + record.rdata.length);
  out.setRange(0, nameBytes.length, nameBytes);
  out.setRange(
    nameBytes.length,
    nameBytes.length + 10,
    head.buffer.asUint8List(),
  );
  out.setRange(nameBytes.length + 10, out.length, record.rdata);
  return out;
}

/// The canonical DNS-SD query for the NetMesh service type.
Uint8List queryBytes() {
  final head = ByteData(12)..setUint16(4, 1); // one question
  final tail = ByteData(4)
    ..setUint16(0, typePtr)
    ..setUint16(2, classInet);
  final nameBytes = encodeName(fullServiceType);
  final out = Uint8List(12 + nameBytes.length + 4);
  out.setRange(0, 12, head.buffer.asUint8List());
  out.setRange(12, 12 + nameBytes.length, nameBytes);
  out.setRange(12 + nameBytes.length, out.length, tail.buffer.asUint8List());
  return out;
}

/// One question of a DNS message.
class DnsQuestion {
  DnsQuestion({required this.name, required this.qtype, required this.qclass});

  final String name;
  final int qtype;
  final int qclass;
}

/// Whether the question asks for a unicast reply (§5.4).
bool wantsUnicast(DnsQuestion question) =>
    (question.qclass & unicastResponseBit) != 0;

/// A parsed DNS message.
class DnsMessage {
  DnsMessage({
    required this.ident,
    required this.flags,
    required this.questions,
    required this.answers,
    required this.authorities,
    required this.additionals,
  });

  final int ident;
  final int flags;
  final List<DnsQuestion> questions;
  final List<DnsRecord> answers;
  final List<DnsRecord> authorities;
  final List<DnsRecord> additionals;
}

/// Whether the message is a response rather than a query.
bool isResponse(DnsMessage message) => (message.flags & 0x8000) != 0;

/// Whether the message is a probe (RFC 6762 §8.2: a query with
/// proposed records in the authority section).
bool isProbe(DnsMessage message) =>
    !isResponse(message) && message.authorities.isNotEmpty;

/// Reads a DNS message, following name compression.
DnsMessage parseMessage(Uint8List msg) {
  if (msg.length < 12) {
    throw FormatException('dnssd: the message is too short for a header');
  }
  final view = ByteData.sublistView(msg);
  final out = DnsMessage(
    ident: view.getUint16(0),
    flags: view.getUint16(2),
    questions: [],
    answers: [],
    authorities: [],
    additionals: [],
  );
  final qdcount = view.getUint16(4);
  final ancount = view.getUint16(6);
  final nscount = view.getUint16(8);
  final arcount = view.getUint16(10);
  var off = 12;
  for (var i = 0; i < qdcount; i++) {
    final decoded = decodeNameAny(msg, off);
    off = decoded.off;
    if (off + 4 > msg.length) {
      throw FormatException('dnssd: the question runs off the end');
    }
    out.questions.add(
      DnsQuestion(
        name: decoded.name,
        qtype: view.getUint16(off),
        qclass: view.getUint16(off + 2),
      ),
    );
    off += 4;
  }
  var parsed = _parseRecords(msg, off, ancount);
  out.answers.addAll(parsed.records);
  off = parsed.off;
  parsed = _parseRecords(msg, off, nscount);
  out.authorities.addAll(parsed.records);
  off = parsed.off;
  parsed = _parseRecords(msg, off, arcount);
  out.additionals.addAll(parsed.records);
  return out;
}

({List<DnsRecord> records, int off}) _parseRecords(
  Uint8List msg,
  int start,
  int count,
) {
  final view = ByteData.sublistView(msg);
  final out = <DnsRecord>[];
  var off = start;
  for (var i = 0; i < count; i++) {
    final decoded = decodeNameAny(msg, off);
    off = decoded.off;
    if (off + 10 > msg.length) {
      throw FormatException('dnssd: a record runs off the end');
    }
    final rtype = view.getUint16(off);
    final rclass = view.getUint16(off + 2);
    final ttl = view.getUint32(off + 4);
    final rdlen = view.getUint16(off + 8);
    final dataStart = off + 10;
    if (dataStart + rdlen > msg.length) {
      throw FormatException("dnssd: a record's data runs off the end");
    }
    final rdata = msg.sublist(dataStart, dataStart + rdlen);
    out.add(
      DnsRecord(
        name: decoded.name,
        rtype: rtype,
        rclass: rclass,
        ttl: ttl,
        rdata: normalizeRData(msg, rtype, rdata, dataStart),
      ),
    );
    off = dataStart + rdlen;
  }
  return (records: out, off: off);
}

/// Writes the names inside a record's data out uncompressed (RFC
/// 6762 §8.2).
Uint8List normalizeRData(
  Uint8List msg,
  int rtype,
  Uint8List rdata,
  int rdataOff,
) {
  try {
    if (rtype == typePtr) {
      final decoded = decodeNameAny(msg, rdataOff);
      return encodeName(decoded.name);
    }
    if (rtype == typeSrv && rdata.length >= 7) {
      final decoded = decodeNameAny(msg, rdataOff + 6);
      final out = Uint8List(6 + encodeName(decoded.name).length);
      out.setRange(0, 6, rdata.sublist(0, 6));
      out.setRange(6, out.length, encodeName(decoded.name));
      return out;
    }
  } catch (_) {
    return rdata;
  }
  return rdata;
}

/// A parsed DNS question.
class DnsQuery {
  DnsQuery({
    required this.id,
    required this.name,
    required this.qtype,
    required this.qclass,
    required this.question,
  });

  final int id;
  final String name;
  final int qtype;
  final int qclass;

  /// The raw question bytes (name + qtype + qclass), for answerBytes.
  final Uint8List question;
}

/// Reads the header and first question of a query. Refuses a
/// response and anything but exactly one question.
DnsQuery parseQuery(Uint8List msg) {
  final parsed = parseMessage(msg);
  if (isResponse(parsed)) {
    throw FormatException('dnssd: the message is a response, not a query');
  }
  if (parsed.questions.length != 1) {
    throw FormatException(
      'dnssd: the query has ${parsed.questions.length} questions, expected 1',
    );
  }
  final decoded = decodeNameAny(msg, 12);
  final question = parsed.questions.first;
  return DnsQuery(
    id: parsed.ident,
    name: decoded.name,
    qtype: question.qtype,
    qclass: question.qclass,
    question: msg.sublist(12, decoded.off + 4),
  );
}

// ----- the packets -----------------------------------------------------------

/// The probe query of RFC 6762 §8.1 for one name.
Uint8List probeBytes(String name, List<DnsRecord> records) {
  final head = ByteData(12)
    ..setUint16(4, 1) // one question
    ..setUint16(8, records.length); // the proposed records
  final question = ByteData(4)
    ..setUint16(0, typeAny)
    ..setUint16(2, classInet | unicastResponseBit);
  final nameBytes = encodeName(name);
  var size = 12 + nameBytes.length + 4;
  final encoded = <Uint8List>[];
  for (final record in records) {
    final bytes = encodeRecord(
      DnsRecord(
        name: record.name,
        rtype: record.rtype,
        rclass: serviceClass(record),
        ttl: 0,
        rdata: record.rdata,
      ),
    );
    encoded.add(bytes);
    size += bytes.length;
  }
  final out = Uint8List(size);
  var at = 0;
  out.setRange(at, at + 12, head.buffer.asUint8List());
  at += 12;
  out.setRange(at, at + nameBytes.length, nameBytes);
  at += nameBytes.length;
  out.setRange(at, at + 4, question.buffer.asUint8List());
  at += 4;
  for (final bytes in encoded) {
    out.setRange(at, at + bytes.length, bytes);
    at += bytes.length;
  }
  return out;
}

/// A response with no question and the given records in the answer.
Uint8List unsolicited(List<DnsRecord> records) {
  final head = ByteData(12)
    ..setUint16(2, responseFlags)
    ..setUint16(6, records.length);
  final parts = <Uint8List>[head.buffer.asUint8List()];
  var size = 12;
  for (final record in records) {
    final bytes = encodeRecord(record);
    parts.add(bytes);
    size += bytes.length;
  }
  final out = Uint8List(size);
  var at = 0;
  for (final part in parts) {
    out.setRange(at, at + part.length, part);
    at += part.length;
  }
  return out;
}

/// The unsolicited announcement of RFC 6762 §8.3.
Uint8List announcementBytes(DnsService service) =>
    unsolicited(serviceRecords(service));

/// The goodbye packet of RFC 6762 §10.1: same records, TTL zero.
Uint8List goodbyeBytes(DnsService service) => unsolicited(
  serviceRecords(service)
      .map(
        (r) => DnsRecord(
          name: r.name,
          rtype: r.rtype,
          rclass: r.rclass,
          ttl: 0,
          rdata: r.rdata,
        ),
      )
      .toList(),
);

/// The answer to a query.
Uint8List answerBytes(Uint8List query, DnsService service) {
  final parsed = parseMessage(query);
  final all = serviceRecords(service);
  var records = answersFor(service, all, parsed.questions);
  records = suppressKnown(records, parsed.answers);
  if (records.isEmpty) return Uint8List(0);
  final head = ByteData(12)
    ..setUint16(0, parsed.ident)
    ..setUint16(2, responseFlags)
    ..setUint16(6, records.length);
  final parts = <Uint8List>[head.buffer.asUint8List()];
  var size = 12;
  for (final record in records) {
    final bytes = encodeRecord(record);
    parts.add(bytes);
    size += bytes.length;
  }
  final out = Uint8List(size);
  var at = 0;
  for (final part in parts) {
    out.setRange(at, at + part.length, part);
    at += part.length;
  }
  return out;
}

/// The records of a service that answer the questions (RFC 6762 §6,
/// RFC 6763 §12.1).
List<DnsRecord> answersFor(
  DnsService service,
  List<DnsRecord> all,
  List<DnsQuestion> questions,
) {
  final out = <DnsRecord>[];
  final instanceNameLower = serviceInstanceFullName(service).toLowerCase();
  for (final question in questions) {
    final name = question.name.toLowerCase();
    if (name == fullServiceType.toLowerCase()) {
      if (question.qtype != typePtr && question.qtype != typeAny) continue;
      out.addAll(all);
    } else if (name == instanceNameLower) {
      if (question.qtype != typeSrv &&
          question.qtype != typeTxt &&
          question.qtype != typeAny) {
        continue;
      }
      out.addAll(all.where((r) => r.rtype != typePtr));
    } else if (name == service.host.toLowerCase()) {
      if (question.qtype != typeA && question.qtype != typeAny) continue;
      out.addAll(all.where((r) => r.rtype == typeA));
    }
  }
  return out;
}

/// Drops the records the querier already has (RFC 6762 §7.1).
List<DnsRecord> suppressKnown(List<DnsRecord> ours, List<DnsRecord> known) {
  if (known.isEmpty) return ours;
  return ours.where((record) => !isKnown(record, known)).toList();
}

/// Whether the querier already has this record.
bool isKnown(DnsRecord record, List<DnsRecord> known) {
  for (final other in known) {
    if (other.name != record.name || other.rtype != record.rtype) continue;
    if (serviceClass(other) != serviceClass(record)) continue;
    if (!_bytesEqual(other.rdata, record.rdata)) continue;
    if (other.ttl * 2 >= record.ttl) return true;
  }
  return false;
}

/// Compares two sets of records the way RFC 6762 §8.2 says: +1 when
/// ours is lexicographically later (ours wins), -1 when earlier, 0
/// when identical.
int compareRecords(List<DnsRecord> ours, List<DnsRecord> theirs) {
  final a = sortedRecords(ours);
  final b = sortedRecords(theirs);
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    final compared = compareRecord(a[i], b[i]);
    if (compared != 0) return compared;
  }
  if (a.length > b.length) return 1;
  if (a.length < b.length) return -1;
  return 0;
}

/// Compares two records: class, then type, then rdata bytes.
int compareRecord(DnsRecord a, DnsRecord b) {
  final ca = serviceClass(a);
  final cb = serviceClass(b);
  if (ca != cb) return ca > cb ? 1 : -1;
  if (a.rtype != b.rtype) return a.rtype > b.rtype ? 1 : -1;
  return _bytesCompare(a.rdata, b.rdata);
}

/// The records in the order the RFC compares them in.
List<DnsRecord> sortedRecords(List<DnsRecord> records) {
  final out = List<DnsRecord>.of(records);
  out.sort((a, b) {
    final ca = serviceClass(a);
    final cb = serviceClass(b);
    if (ca != cb) return ca - cb;
    if (a.rtype != b.rtype) return a.rtype - b.rtype;
    return _bytesCompare(a.rdata, b.rdata);
  });
  return out;
}

/// Whether two records are in conflict (RFC 6762 §9).
bool conflicting(DnsRecord ours, DnsRecord theirs) {
  if (ours.name != theirs.name || ours.rtype != theirs.rtype) return false;
  if (serviceClass(ours) != serviceClass(theirs)) return false;
  return !_bytesEqual(ours.rdata, theirs.rdata);
}

/// The answer to a query, for a service described by its parts.
Uint8List responseBytes(
  Uint8List query,
  String peerId,
  int port,
  String address, [
  List<String> capabilities = const [],
  List<String> protocols = const [],
]) => answerBytes(
  query,
  defaultService(peerId, port, address, capabilities, protocols),
);

/// The answer to a parsed query.
Uint8List buildResponse(
  DnsQuery query,
  String peerId,
  int port,
  String address, [
  List<String> capabilities = const [],
  List<String> protocols = const [],
]) => answerBytes(
  query.question,
  defaultService(peerId, port, address, capabilities, protocols),
);

/// Turns an IPv4 address into the four bytes of an A record's rdata.
Uint8List addressToBytes(String address) {
  final parts = address.split('.');
  if (parts.length != 4) {
    throw FormatException('dnssd: $address is not an IPv4 address');
  }
  final out = Uint8List(4);
  for (var i = 0; i < 4; i++) {
    final n = int.tryParse(parts[i]);
    if (n == null || n < 0 || n > 255) {
      throw FormatException('dnssd: $address is not an IPv4 address');
    }
    out[i] = n;
  }
  return out;
}

// ----- helpers ----------------------------------------------------------------

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Unsigned lexicographic byte comparison.
int _bytesCompare(Uint8List a, Uint8List b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
  }
  return a.length.compareTo(b.length);
}

/// Removes the cache-flush bit from every record in a message.
Uint8List stripFlush(Uint8List packet) {
  final out = Uint8List.fromList(packet);
  DnsMessage parsed;
  try {
    parsed = parseMessage(out);
  } catch (_) {
    return out;
  }
  var off = 12;
  try {
    for (final _ in parsed.questions) {
      final decoded = decodeNameAny(out, off);
      off = decoded.off + 4;
    }
    for (final section in [
      parsed.answers,
      parsed.authorities,
      parsed.additionals,
    ]) {
      for (final _ in section) {
        final decoded = decodeNameAny(out, off);
        off = decoded.off;
        if (off + 10 > out.length) return out;
        out[off + 2] &= 0x7f; // class high byte: clear flush bit
        final rdlen = ByteData.sublistView(out).getUint16(off + 8);
        off += 10 + rdlen;
      }
    }
  } catch (_) {
    return out;
  }
  return out;
}

/// The address of this host on its outbound interface — the first
/// non-internal IPv4, else any IPv4, else loopback.
Future<String> primaryAddress() async {
  try {
    final ifaces = await NetworkInterface.list();
    for (final iface in ifaces) {
      for (final addr in iface.addresses) {
        if (addr.type == InternetAddressType.IPv4 && !addr.isLoopback) {
          return addr.address;
        }
      }
    }
    for (final iface in ifaces) {
      for (final addr in iface.addresses) {
        if (addr.type == InternetAddressType.IPv4) return addr.address;
      }
    }
  } catch (_) {
    // Fall through to loopback.
  }
  return '127.0.0.1';
}
