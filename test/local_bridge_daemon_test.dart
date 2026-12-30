import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/database/local_database.dart';
import 'package:device_assistant/core/network/local_bridge_daemon.dart';
import 'package:device_assistant/core/network/pc_remote_session.dart';

void main() {
  const token = 'test-pairing-token';

  late Directory tempDir;
  late LocalDatabase db;
  late HttpClient http;

  Future<LocalBridgeDaemon> startDaemon({
    String? authToken = token,
    int maxSseClients = 8,
    int maxSessionSockets = 8,
    int maxScreenSubscribers = 8,
  }) async {
    final daemon = LocalBridgeDaemon(
      database: db,
      authToken: authToken,
      preferredPort: 0,
      enableTls: false,
      maxSseClients: maxSseClients,
      maxSessionSockets: maxSessionSockets,
      maxScreenSubscribers: maxScreenSubscribers,
    );
    final url = await daemon.start();
    expect(url, isNotNull);
    return daemon;
  }

  Future<HttpClientResponse> get(
    LocalBridgeDaemon daemon,
    String path, {
    String? auth,
  }) async {
    final request =
        await http.getUrl(Uri.parse('${daemon.baseUrl}$path'));
    if (auth != null) request.headers.set('x-zen-auth-token', auth);
    return request.close();
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('bridge_daemon_test_');
    db = LocalDatabase();
    await db.initialize(baseDirectory: tempDir);
    http = HttpClient();
  });

  tearDown(() async {
    http.close(force: true);
    db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('authentication', () {
    test('public endpoints work without a token', () async {
      final daemon = await startDaemon();
      addTearDown(daemon.stop);
      final response = await get(daemon, '/health');
      expect(response.statusCode, HttpStatus.ok);
      await response.drain<void>();
    });

    test('protected endpoints reject missing and wrong tokens', () async {
      final daemon = await startDaemon();
      addTearDown(daemon.stop);

      final missing = await get(daemon, '/api/store/memory');
      expect(missing.statusCode, HttpStatus.unauthorized);
      await missing.drain<void>();

      final wrong = await get(daemon, '/api/store/memory', auth: 'nope');
      expect(wrong.statusCode, HttpStatus.unauthorized);
      await wrong.drain<void>();
    });

    test('accepts the token via header and legacy query parameter', () async {
      final daemon = await startDaemon();
      addTearDown(daemon.stop);

      final viaHeader = await get(daemon, '/api/store/memory', auth: token);
      expect(viaHeader.statusCode, HttpStatus.ok);
      await viaHeader.drain<void>();

      final viaQuery =
          await get(daemon, '/api/store/memory?token=$token');
      expect(viaQuery.statusCode, HttpStatus.ok);
      await viaQuery.drain<void>();
    });

    test('locks out an address after repeated auth failures', () async {
      final daemon = await startDaemon();
      addTearDown(daemon.stop);

      for (var i = 0; i < 10; i++) {
        final response =
            await get(daemon, '/api/store/memory', auth: 'bad-$i');
        expect(response.statusCode, HttpStatus.unauthorized);
        await response.drain<void>();
      }

      // Even the correct token is refused while the address is locked out.
      final locked = await get(daemon, '/api/store/memory', auth: token);
      expect(locked.statusCode, HttpStatus.tooManyRequests);
      await locked.drain<void>();
    });
  });

  group('connection caps', () {
    test('rejects SSE subscribers beyond the cap', () async {
      final daemon = await startDaemon(maxSseClients: 1);
      addTearDown(daemon.stop);

      final firstRequest = await http.getUrl(
        Uri.parse('${daemon.baseUrl}/api/events'),
      );
      firstRequest.headers.set('x-zen-auth-token', token);
      final firstResponse = await firstRequest.close();
      expect(firstResponse.statusCode, HttpStatus.ok);
      final subscription = firstResponse.listen((_) {});
      addTearDown(subscription.cancel);

      final second = await get(daemon, '/api/events', auth: token);
      expect(second.statusCode, HttpStatus.serviceUnavailable);
      await second.drain<void>();
    });

    test('rejects WebSocket sessions beyond the cap', () async {
      final daemon = await startDaemon(maxSessionSockets: 1);
      addTearDown(daemon.stop);

      final first = await PcRemoteSession.connect(
        daemon.baseUrl!,
        authToken: token,
      );
      addTearDown(first.dispose);
      // session_info is sent after the daemon registers the socket, so
      // receiving it guarantees the session cap is engaged.
      await first.messages
          .firstWhere((m) => m['type'] == 'session_info')
          .timeout(const Duration(seconds: 10));

      await expectLater(
        PcRemoteSession.connect(daemon.baseUrl!, authToken: token),
        throwsA(anything),
      );
    });

    test('rejects screen subscriptions beyond the cap', () async {
      final daemon = await startDaemon(
        maxSessionSockets: 2,
        maxScreenSubscribers: 1,
      );
      addTearDown(daemon.stop);

      final first = await PcRemoteSession.connect(
        daemon.baseUrl!,
        authToken: token,
      );
      final second = await PcRemoteSession.connect(
        daemon.baseUrl!,
        authToken: token,
      );
      addTearDown(first.dispose);
      addTearDown(second.dispose);

      final secondError = second.messages
          .firstWhere((m) => m['type'] == 'error')
          .timeout(const Duration(seconds: 10));
      final firstAck = first.messages
          .firstWhere(
            (m) =>
                m['type'] == 'session_info' &&
                m['data'] is Map &&
                (m['data'] as Map)['screen_subscribed'] == true,
          )
          .timeout(const Duration(seconds: 10));

      first.subscribeScreen();
      await firstAck;
      second.subscribeScreen();

      final error = await secondError;
      expect(error['error'], contains('screen subscribers'));
    });
  });

  group('WebSocket session auth', () {
    test('connects with the header token and rejects missing token',
        () async {
      final daemon = await startDaemon();
      addTearDown(daemon.stop);

      final session = await PcRemoteSession.connect(
        daemon.baseUrl!,
        authToken: token,
      );
      addTearDown(session.dispose);
      // session_info is the first message on a healthy socket.
      final info = await session.messages
          .firstWhere((m) => m['type'] == 'session_info')
          .timeout(const Duration(seconds: 10));
      expect(info['type'], 'session_info');

      await expectLater(
        PcRemoteSession.connect(daemon.baseUrl!),
        throwsA(anything),
      );
    });
  });
}
