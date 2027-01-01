import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/network/decision_engine.dart';
import 'package:device_assistant/core/security/key_vault.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DecisionEngine', () {
    late KeyVault vault;

    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      vault = KeyVault(skipEnvFallback: true);
    });

    DecisionEngine engineWith(http.Client client) =>
        DecisionEngine(keyVault: vault, client: client);

    test('isConfigured is false without a NIM key', () async {
      final engine = engineWith(MockClient((_) async => http.Response('', 500)));
      expect(await engine.isConfigured, isFalse);
      expect(await engine.isComplexTask(prompt: 'hi'), isNull);
    });

    test('noul parses the yes-probability from answers', () async {
      await vault.setNvidiaNimApiKey('nim-test-key');
      await vault.setDecisionModel(DecisionModels.nemotron);

      http.Request? captured;
      final client = MockClient((request) async {
        captured = request;
        return http.Response(
          jsonEncode({
            'model': 'nvidia/nemotron-3.5-decision-8b',
            'answers': {
              'q': {
                'type': 'noul',
                'noul': 0.9,
                'probabilities': {'yes': 0.9, 'no': 0.1},
                'confidence': 0.9,
              },
            },
            'usage': {'input_tokens': 10, 'output_tokens': 1},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final engine = engineWith(client);
      final p = await engine.noul(state: 'test state', instructions: 'Is it?');
      expect(p, 0.9);
      expect(captured!.url.path, endsWith('/v1/systemone'));
      expect(captured!.headers['authorization'], 'Bearer nim-test-key');
      final body = jsonDecode(captured!.body) as Map<String, dynamic>;
      expect(body['model'], DecisionModels.nemotron);
      expect(body['state'], 'test state');
      expect(
        (body['questions'] as Map)['q']['type'],
        'noul',
      );
    });

    test('choice returns the selected option id', () async {
      await vault.setNvidiaNimApiKey('nim-test-key');
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'answers': {
              'q': {
                'type': 'choice',
                'choice': 'billing',
                'probabilities': {'billing': 0.9, 'tech': 0.1},
                'confidence': 0.9,
              },
            },
          }),
          200,
        ),
      );
      final selected = await engineWith(client).choice(
        state: 'help me with my invoice',
        options: {'billing': 'Payments', 'tech': 'Bugs'},
      );
      expect(selected, 'billing');
    });

    test('score normalizes the level index to 0..1', () async {
      await vault.setNvidiaNimApiKey('nim-test-key');
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'answers': {
              'q': {'type': 'score', 'score': 3.0},
            },
          }),
          200,
        ),
      );
      // 5 levels → indices 0..4; score 3.0 → 0.75
      final s = await engineWith(client).score(
        state: 'rate this',
        levels: ['a', 'b', 'c', 'd', 'e'],
      );
      expect(s, closeTo(0.75, 0.001));
    });

    test('HTTP errors and malformed bodies return null', () async {
      await vault.setNvidiaNimApiKey('nim-test-key');
      final failing = engineWith(
        MockClient((_) async => http.Response('nope', 500)),
      );
      expect(await failing.noul(state: 's', instructions: 'i'), isNull);

      final malformed = engineWith(
        MockClient((_) async => http.Response('not json', 200)),
      );
      expect(await malformed.noul(state: 's', instructions: 'i'), isNull);
    });

    test('isComplexTask maps probability to a boolean verdict', () async {
      await vault.setNvidiaNimApiKey('nim-test-key');
      var calls = 0;
      final client = MockClient((_) async {
        calls++;
        return http.Response(
          jsonEncode({
            'answers': {
              'q': {'type': 'noul', 'noul': calls.isEven ? 0.9 : 0.1},
            },
          }),
          200,
        );
      });
      final engine = engineWith(client);
      expect(await engine.isComplexTask(prompt: 'hello'), isFalse);
      expect(await engine.isComplexTask(prompt: 'plan my taxes'), isTrue);
    });
  });
}
