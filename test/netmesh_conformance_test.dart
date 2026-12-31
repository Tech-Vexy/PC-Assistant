// NetMesh Dart port — conformance tests.
//
// Reads the shared vectors in vendor/netmesh/test/ (the same files
// the Go, TypeScript, Python, Rust and Kotlin suites read) and
// verifies the Dart port reproduces every pinned byte. A failure
// here means the port drifts from the wire contract — do not pass
// it silently.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:device_assistant/core/network/netmesh/admission.dart';
import 'package:device_assistant/core/network/netmesh/announce.dart';
import 'package:device_assistant/core/network/netmesh/canonical.dart';
import 'package:device_assistant/core/network/netmesh/dnssd.dart';
import 'package:device_assistant/core/network/netmesh/envelope.dart';
import 'package:device_assistant/core/network/netmesh/identity.dart';
import 'package:device_assistant/core/network/netmesh/secure.dart';
import 'package:device_assistant/core/network/netmesh/translate.dart';

const _vectorsDir = 'vendor/netmesh/test';

Map<String, dynamic> _load(String name) =>
    jsonDecode(File('$_vectorsDir/$name').readAsStringSync())
        as Map<String, dynamic>;

String _hex(Uint8List b) => bytesToHex(b);
Uint8List _unhex(String s) => hexToBytes(s);

// ---------------------------------------------------------------------------
// admission_vectors.json — SPEC §11.2 freshness + replay, case for case.
// ---------------------------------------------------------------------------

void main() {
  group('admission vectors', () {
    final v = _load('admission_vectors.json');
    final now = parseTimestamp(v['now'] as String);

    test('every case is answered the way the file says', () {
      final cases = v['cases'] as List;
      expect(cases, isNotEmpty);
      for (final raw in cases) {
        final c = raw as Map<String, dynamic>;
        final cache = ReplayCache();
        for (final s in c['seen'] as List) {
          final seen = s as Map<String, dynamic>;
          cache.checkAndAdd(seen['kind'] as String, seen['id'] as String, now);
        }
        final env = c['envelope'] as Map<String, dynamic>;
        final verdict = check(
          AdmissionEnvelope(
            type: env['type'] as String,
            id: env['id'] as String,
            ts: env['ts'] as String,
          ),
          now,
          cache,
        );
        expect(verdict.name, c['verdict'], reason: c['name'] as String);
      }
    });

    test('the vectors pin the five-minute window', () {
      expect(v['maxClockSkewSeconds'], 300);
      expect(maxClockSkewMs, 300000);
      expect(defaultRetentionMs, maxClockSkewMs);
      expect(defaultMaxSize, 100000);
    });

    test('the freshness window is inclusive', () {
      final at = DateTime.now().millisecondsSinceEpoch;
      String ago(int delta) => newRfc3339(
        DateTime.fromMillisecondsSinceEpoch(at - delta, isUtc: true),
      );
      expect(checkFreshnessAt(ago(300000), at), Verdict.ok);
      expect(checkFreshnessAt(ago(300001), at), Verdict.stale);
      expect(checkFreshnessAt(ago(-300000), at), Verdict.ok);
      expect(checkFreshnessAt(ago(-300001), at), Verdict.future);
    });

    test('a timestamp is read at its own offset', () {
      final utc = parseTimestamp('2026-01-01T00:00:00.000Z');
      expect(parseTimestamp('2026-01-01T02:00:00.000+02:00'), utc);
      expect(parseTimestamp('2025-12-31T22:00:00.000-02:00'), utc);
      expect(parseTimestamp('2026-01-01T00:00:00Z'), utc);
    });

    test('a malformed timestamp is refused', () {
      expect(() => parseTimestamp('2026-01-01'), throwsFormatException);
      expect(() => parseTimestamp('not a timestamp'), throwsFormatException);
      expect(
        () => parseTimestamp('2026-13-01T00:00:00Z'),
        throwsFormatException,
      );
    });

    test('the replay cache forgets an id after the retention window', () {
      final cache = ReplayCache(1000, 100);
      const now = 1000000;
      expect(cache.checkAndAdd('env', 'id-1', now), isTrue);
      expect(cache.checkAndAdd('env', 'id-1', now), isFalse);
      expect(cache.checkAndAdd('env', 'id-1', now + 2000), isTrue);
    });

    test('the replay cache counts what it refused', () {
      final cache = ReplayCache();
      const now = 1000000;
      cache.checkAndAdd('env', 'id-1', now);
      cache.checkAndAdd('env', 'id-2', now);
      cache.checkAndAdd('env', 'id-1', now);
      final stats = cache.stats();
      expect(stats.replays, 1);
      expect(stats.fresh, 2);
      expect(stats.size, 2);
    });

    test('the replay cache is bounded', () {
      final cache = ReplayCache(60000, 3);
      const now = 1000000;
      cache.checkAndAdd('env', 'a', now);
      cache.checkAndAdd('env', 'b', now);
      cache.checkAndAdd('env', 'c', now);
      expect(cache.stats().size, 3);
      cache.checkAndAdd('env', 'd', now);
      expect(cache.stats().size, 3);
    });

    test('the address rule', () {
      expect(addressedToUs('', 'me'), isTrue);
      expect(addressedToUs('me', 'me'), isTrue);
      expect(addressedToUs('somebody-else', 'me'), isFalse);
      expect(addressedToUs('<broadcast>', 'me'), isTrue);
      expect(addressedToUs('<router>', 'me'), isTrue);
    });

    test('the capability gate', () {
      final gate = CapabilityGate();
      expect(gate.isEnabled(), isFalse);
      gate.requireCapability('SKILL_REQUEST');
      expect(gate.allow('peer', 'SKILL_REQUEST'), isTrue);
      gate.enable();
      expect(gate.isEnabled(), isTrue);
      expect(gate.allow('peer', 'SKILL_REQUEST'), isFalse);

      gate.recordCapabilities('peer', ['summarise']);
      expect(gate.allow('peer', 'SKILL_REQUEST'), isTrue);
      expect(gate.allow('other', 'SKILL_REQUEST'), isFalse);
      expect(gate.allow('other', 'SKILL_RESPONSE'), isTrue);

      expect(gate.peerCount(), 1);
      expect(gate.hasCapability('peer', 'summarise'), isTrue);
      expect(gate.hasCapability('peer', 'nothing'), isFalse);
      gate.revokeCapabilities('peer');
      expect(gate.allow('peer', 'SKILL_REQUEST'), isFalse);
      expect(gate.peerCount(), 0);
    });
  });

  // -------------------------------------------------------------------------
  // secure_vectors.json — card, X25519, HKDF session key, XChaCha20-Poly1305.
  // -------------------------------------------------------------------------

  group('secure vectors', () {
    final v = _load('secure_vectors.json');
    late AgentCard card;

    AgentCard cardFrom(Map<String, dynamic> fields, String signature) =>
        AgentCard.fromJson({...fields, 'signature': signature});

    setUpAll(() {
      card = cardFrom(
        v['card']['fields'] as Map<String, dynamic>,
        v['card']['signature'] as String,
      );
    });

    test('the card canonical bytes match', () {
      expect(utf8.decode(cardCanonicalBytes(card)), v['card']['canonical']);
    });

    test(
      'the Go-produced card signature verifies; a tampered one does not',
      () async {
        expect(await verifyCard(card), isTrue);
        final tampered = AgentCard.fromJson({
          ...card.toJson(),
          'displayName': 'coordinator-b',
        });
        expect(await verifyCard(tampered), isFalse);
      },
    );

    test('the X25519 shared secret matches Go', () async {
      final shared = await sharedSecret(
        _unhex(
          '1122334455667788990011223344556677889900112233445566778899001122',
        ),
        _unhex(
          'ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100',
        ),
      );
      expect(_hex(shared), v['sessionKey']['shared']);
    });

    test('the session key matches Go and is symmetric', () async {
      final localPub = _unhex(v['sessionKey']['localPub'] as String);
      final remotePub = _unhex(v['sessionKey']['remotePub'] as String);
      final shared = _unhex(v['sessionKey']['shared'] as String);
      final key = await sessionKey(localPub, remotePub, shared);
      expect(_hex(key), v['sessionKey']['key']);
      final mirrored = await sessionKey(remotePub, localPub, shared);
      expect(_hex(mirrored), _hex(key));
    });

    test('the signed envelope canonical bytes and signature verify', () async {
      final envJson = (v['signedEnvelope']['envelope'] as Map)
          .cast<String, dynamic>();
      final env = Envelope.fromJson(envJson);
      expect(
        utf8.decode(canonical(canonicalizeEnvelope(env))),
        v['signedEnvelope']['canonical'],
      );
      expect(await checkSignature(env), SignatureVerdict.ok);

      final tamperedPayload = Map<String, dynamic>.from(
        envJson['payload'] as Map,
      );
      tamperedPayload['ct'] =
          'B${(tamperedPayload['ct'] as String).substring(1)}';
      final tampered = Envelope.fromJson({
        ...envJson,
        'payload': tamperedPayload,
      });
      expect(await checkSignature(tampered), SignatureVerdict.invalid);
    });

    test('the sealed payload matches Go byte for byte', () async {
      final sealed = v['sealed'] as Map<String, dynamic>;
      final key = _unhex(sealed['key'] as String);
      final plaintext = _unhex(sealed['plaintext'] as String);
      final headerJson = sealed['envelope'] as Map<String, dynamic>;
      final header = EnvelopeHeader(
        type: headerJson['type'] as String,
        from: headerJson['from'] as String,
        to: headerJson['to'] as String,
        id: headerJson['id'] as String,
      );
      expect(_hex(aad(header)), sealed['aad']);

      final payload = sealPayload(
        key,
        plaintext,
        header,
        nonce: _unhex(sealed['nonce'] as String),
      );
      expect(jsonEncode(payload.toJson()), sealed['payload']);

      final opened = openPayload(
        key,
        EncryptedPayload.fromJson(
          jsonDecode(sealed['payload'] as String) as Map<String, dynamic>,
        ),
        header,
      );
      expect(_hex(opened), sealed['plaintext']);
    });
  });

  // -------------------------------------------------------------------------
  // conformance_vectors.json — envelope canonical form + sign/verify.
  // -------------------------------------------------------------------------

  group('conformance vectors', () {
    final v = _load('conformance_vectors.json');

    test('the pinned canonical form matches', () {
      for (final ex in v['canonical_form_examples'] as List) {
        final e = ex as Map<String, dynamic>;
        final env = e['envelope'] as Map<String, dynamic>;
        final m = <String, dynamic>{
          'type': env['type'],
          'version': env['version'],
          'from': env['from'],
          'to': env['to'],
          'sessionId': env['sessionId'] ?? '',
          'id': env['id'],
          'ts': env['ts'],
          'payload': env['payload'],
          'signature': env['signature'] ?? '',
        };
        expect(
          canonicalize(m),
          e['expected_canonical'],
          reason: e['name'] as String,
        );
      }
    });

    test('every vector can be signed and verified; tampering fails', () async {
      for (final raw in v['vectors'] as List) {
        final vec = raw as Map<String, dynamic>;
        final name = vec['name'] as String;
        final vecEnv = vec['envelope'] as Map<String, dynamic>;
        final kp = await KeyPair.generate();
        final env = Envelope(
          type: vecEnv['type'] as String,
          version: vecEnv['version'] as String,
          from: peerIdFromPublicKey(kp.pub),
          to: vecEnv['to'] as String,
          sessionId: vecEnv['sessionId'] as String? ?? '',
          id: vecEnv['id'] as String,
          ts: vecEnv['ts'] as String,
          payload: vecEnv['payload'],
          signature: '',
        );
        final sig = await signEnvelope(kp, env);
        expect(sig, isNotEmpty, reason: name);
        final signed = Envelope.fromJson({...env.toJson(), 'signature': sig});
        expect(await verifyEnvelope(kp.pub, signed), isTrue, reason: name);
        final tampered = Envelope.fromJson({
          ...signed.toJson(),
          'payload': {'tampered': true},
        });
        expect(await verifyEnvelope(kp.pub, tampered), isFalse, reason: name);
      }
    });
  });

  // -------------------------------------------------------------------------
  // mdns_vectors.json — the DNS-SD wire contract, byte for byte.
  // -------------------------------------------------------------------------

  group('mdns vectors', () {
    final v = _load('mdns_vectors.json');

    DnsService service() => defaultService(
      v['peerId'] as String,
      v['port'] as int,
      v['address'] as String,
      (v['capabilities'] as List).cast<String>(),
      (v['protocols'] as List).cast<String>(),
    );

    test('the canonical query matches the vector', () {
      expect(_hex(queryBytes()), v['queryHex']);
    });

    test('the canonical answer matches the vector', () {
      expect(_hex(answerBytes(queryBytes(), service())), v['answerHex']);
    });

    test('the canonical probe matches the vector', () {
      final svc = service();
      final instance = serviceInstanceFullName(svc);
      final probe = probeBytes(instance, uniqueRecords(svc, instance));
      expect(_hex(probe), v['probeHex']);
    });

    test('the canonical host probe matches the vector', () {
      final svc = service();
      final probe = probeBytes(svc.host, uniqueRecords(svc, svc.host));
      expect(_hex(probe), v['probeHostHex']);
    });

    test('the canonical announcement matches the vector', () {
      expect(_hex(announcementBytes(service())), v['announcementHex']);
    });

    test('the canonical goodbye matches the vector', () {
      expect(_hex(goodbyeBytes(service())), v['goodbyeHex']);
    });

    test('the names match the vector', () {
      expect(instanceName(v['peerId'] as String), v['instance']);
      expect(hostName(v['peerId'] as String), v['host']);
      expect(instanceFullName(v['peerId'] as String), v['instanceFullName']);
    });

    test('the TXT records match the vector', () {
      expect(
        txtRecords(
          v['peerId'] as String,
          (v['capabilities'] as List).cast<String>(),
          (v['protocols'] as List).cast<String>(),
        ),
        v['txt'],
      );
    });

    test('the record layout matches the vector', () {
      final records = answerRecords(
        v['peerId'] as String,
        v['port'] as int,
        v['address'] as String,
        (v['capabilities'] as List).cast<String>(),
        (v['protocols'] as List).cast<String>(),
      );
      expect(records, (v['records'] as List).cast<String>());
    });

    test('the TTLs match the vector', () {
      expect(ttlSeconds, v['ttlSeconds']);
      expect(srvTtlSeconds, v['srvTTLSeconds']);
      expect(hostTtlSeconds, v['hostTTLSeconds']);
      expect(cacheFlushBit, v['cacheFlushBit']);
      expect(unicastResponseBit, v['unicastResponseBit']);
    });

    test('a name is encoded as labels', () {
      expect(
        _hex(encodeName('_netmesh._tcp.local.')),
        '085f6e65746d657368045f746370056c6f63616c00',
      );
    });

    test('a name is decoded back', () {
      final decoded = decodeName(
        _unhex('085f6e65746d657368045f746370056c6f63616c0072657374'),
        0,
      );
      expect(decoded.name, '_netmesh._tcp.local.');
      expect(decoded.off, 21);
    });

    test('the TXT records can be read back', () {
      final txt = (v['txt'] as List).cast<String>();
      expect(parseTxt(txt, 'peerId').$1, v['peerId']);
      expect(parseTxt(txt, 'peerId').$2, isTrue);
      expect(
        splitList(parseTxt(txt, 'caps').$1),
        (v['capabilities'] as List).cast<String>(),
      );
    });

    test('an agent without capabilities is still findable', () {
      final records = txtRecords(v['peerId'] as String, const [], const []);
      expect(records.length, 3);
      expect(records[0], 'peerId=${v['peerId']}');
    });
  });

  // -------------------------------------------------------------------------
  // translate_vectors.json — the five cross-framework conversions,
  // byte for byte in canonical form.
  // -------------------------------------------------------------------------

  group('translate vectors', () {
    final v = _load('translate_vectors.json');

    Object? runFn(String fn, Map<String, dynamic> input) {
      switch (fn) {
        case 'openAIToAnthropicMessage':
          return openAIToAnthropicMessage(input);
        case 'anthropicToOpenAIMessage':
          return anthropicToOpenAIMessage(input);
        case 'anthropicToGoogleContent':
          return anthropicToGoogleContent(input);
        case 'googleToAnthropicContent':
          return googleToAnthropicContent(input);
        case 'openAIToGoogleMessage':
          return openAIToGoogleMessage(input);
        default:
          throw ArgumentError('unknown fn $fn');
      }
    }

    test('every case produces the pinned output', () {
      for (final raw in v['cases'] as List) {
        final c = raw as Map<String, dynamic>;
        final name = c['name'] as String;
        final input = Map<String, dynamic>.from(
          c['input'] as Map<String, dynamic>,
        );
        final expectedError = c['error'] as String?;
        if (expectedError != null) {
          try {
            runFn(c['fn'] as String, input);
            fail('$name: expected ConvertError');
          } on ConvertError catch (e) {
            expect(e.toString(), expectedError, reason: name);
          }
          continue;
        }
        final result = runFn(c['fn'] as String, input);
        expect(canonicalize(result), canonicalize(c['output']), reason: name);
      }
    });
  });

  // -------------------------------------------------------------------------
  // announce_vectors.json — the dual-signature announcement.
  // -------------------------------------------------------------------------

  group('announce vectors', () {
    final v = _load('announce_vectors.json');

    Announcement announcementFrom(Map<String, dynamic> fields) =>
        Announcement.fromJson(fields);

    test('the announcement canonical bytes match', () {
      final a = announcementFrom(
        Map<String, dynamic>.from(
          v['announcement']['fields'] as Map<String, dynamic>,
        ),
      );
      expect(
        utf8.decode(announcementCanonicalBytes(a)),
        v['announcement']['canonical'],
      );
    });

    test(
      'the pinned announcement verifies; a tampered address does not',
      () async {
        final a = announcementFrom(
          Map<String, dynamic>.from(
            v['announcement']['fields'] as Map<String, dynamic>,
          ),
        );
        expect(await verifyAnnouncement(a), isTrue);

        final redirected = Announcement(
          version: a.version,
          card: a.card,
          transport: a.transport,
          address: '203.0.113.7:7777',
          signature: a.signature,
        );
        expect(await verifyAnnouncement(redirected), isFalse);
      },
    );

    test('capabilities and protocols come off the card', () {
      final a = announcementFrom(
        Map<String, dynamic>.from(
          v['announcement']['fields'] as Map<String, dynamic>,
        ),
      );
      expect(
        announcementCapabilities(a),
        (v['card']['fields']['capabilities'] as List).cast<String>(),
      );
      expect(
        announcementProtocols(a),
        (v['card']['fields']['supportedProtocols'] as List).cast<String>(),
      );
    });
  });
}
