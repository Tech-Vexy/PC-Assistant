import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/network/tls_pinning.dart';

void main() {
  // A structurally valid PEM wrapper around arbitrary DER bytes — the
  // fingerprint helpers only need decodable base64, not a real certificate.
  String pemForBytes(List<int> bytes) =>
      '-----BEGIN CERTIFICATE-----\n'
      '${base64.encode(bytes)}\n'
      '-----END CERTIFICATE-----\n';

  group('derFromPem', () {
    test('extracts DER bytes from a PEM block', () {
      final der = derFromPem(pemForBytes([1, 2, 3, 4]));
      expect(der, isNotNull);
      expect(der, equals(Uint8List.fromList([1, 2, 3, 4])));
    });

    test('returns null for non-PEM input', () {
      expect(derFromPem('not a pem'), isNull);
      expect(derFromPem(''), isNull);
    });
  });

  group('sha256FingerprintForPem', () {
    test('matches sha256 of the decoded DER', () {
      final der = Uint8List.fromList(List.generate(64, (i) => i));
      final fp = sha256FingerprintForPem(pemForBytes(der));
      expect(fp, sha256.convert(der).toString());
      expect(fp, matches(RegExp(r'^[0-9a-f]{64}$')));
    });

    test('is stable and content-sensitive', () {
      final a = sha256FingerprintForPem(pemForBytes([9, 9, 9]));
      final b = sha256FingerprintForPem(pemForBytes([9, 9, 8]));
      expect(a, isNotNull);
      expect(a, equals(sha256FingerprintForPem(pemForBytes([9, 9, 9]))));
      expect(a, isNot(b));
    });
  });

  group('createPinnedHttpClient', () {
    test('returns null without a fingerprint', () {
      expect(createPinnedHttpClient(null), isNull);
      expect(createPinnedHttpClient(''), isNull);
      expect(createPinnedHttpClient('   '), isNull);
    });

    test('returns a client for a non-empty fingerprint', () {
      final client = createPinnedHttpClient('a' * 64);
      expect(client, isNotNull);
      client!.close();
    });
  });
}
