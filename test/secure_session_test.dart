import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/network/netmesh/envelope.dart';
import 'package:device_assistant/core/network/netmesh/identity.dart';
import 'package:device_assistant/core/network/netmesh/secure.dart';
import 'package:device_assistant/core/network/netmesh/secure_session.dart';
import 'package:device_assistant/core/network/netmesh/transport.dart';

void main() {
  const handshakeTimeout = Duration(seconds: 15);

  test(
    'dial/accept completes the handshake and round-trips sealed frames',
    () async {
      final kpA = await KeyPair.generate();
      final kpB = await KeyPair.generate();
      final cardA = await newAgentCard(kpA);
      final cardB = await newAgentCard(kpB);

      final serverReady = Completer<Session>();
      final listener = await TcpListener.bind(
        host: '127.0.0.1',
        port: 0,
        localPeerId: 'b',
        onConnect: (stream) {
          unawaited(
            Session.accept(stream, kpB, SessionOpts(card: cardB))
                .then((s) {
                  if (!serverReady.isCompleted) serverReady.complete(s);
                })
                .catchError((_) {}),
          );
        },
      );
      addTearDown(listener.close);

      final dialStream = await dialTcp(
        '127.0.0.1',
        listener.boundPort,
        localPeerId: 'a',
        remotePeerId: 'b',
      );
      final client = await Session.dial(
        dialStream,
        kpA,
        cardB.agentId,
        SessionOpts(card: cardA, expectedPeer: cardB.agentId),
      ).timeout(handshakeTimeout);
      final server = await serverReady.future.timeout(handshakeTimeout);
      addTearDown(client.close);
      addTearDown(server.close);

      expect(client.encrypted(), isTrue);
      expect(server.encrypted(), isTrue);
      expect(client.key(), equals(server.key()));
      expect(client.sessionId(), equals(server.sessionId()));
      expect(client.peer(), equals(cardB.agentId));
      expect(server.peer(), equals(cardA.agentId));

      // A sealed envelope round-trips with its payload intact.
      final received = Completer<Envelope>();
      unawaited(() async {
        try {
          final env = await server.recv();
          if (!received.isCompleted) received.complete(env);
        } catch (_) {}
      }());
      await client.send(
        newEnvelope(
          type: 'PING',
          from: cardA.agentId,
          to: cardB.agentId,
          payload: const {'probe': 42},
        ),
      );
      final env = await received.future.timeout(const Duration(seconds: 10));
      expect(env.type, 'PING');
      expect(env.payload, isA<Map>());
      expect((env.payload as Map)['probe'], 42);
    },
  );

  test('dial rejects a peer whose card does not match expectedPeer', () async {
    final kpA = await KeyPair.generate();
    final kpB = await KeyPair.generate();
    final cardA = await newAgentCard(kpA);
    final cardB = await newAgentCard(kpB);

    Session? serverSession;
    final serverReady = Completer<Session>();
    final listener = await TcpListener.bind(
      host: '127.0.0.1',
      port: 0,
      localPeerId: 'b',
      onConnect: (stream) {
        unawaited(
          Session.accept(stream, kpB, SessionOpts(card: cardB))
              .then((s) {
                serverSession = s;
                if (!serverReady.isCompleted) serverReady.complete(s);
              })
              .catchError((_) {}),
        );
      },
    );
    addTearDown(listener.close);

    final dialStream = await dialTcp(
      '127.0.0.1',
      listener.boundPort,
      localPeerId: 'a',
      remotePeerId: 'b',
    );
    // Pin the wrong peer id — the handshake must fail rather than
    // silently accept the impostor's card.
    await expectLater(
      Session.dial(
        dialStream,
        kpA,
        cardB.agentId,
        SessionOpts(card: cardA, expectedPeer: 'deadbeef'),
      ).timeout(handshakeTimeout),
      throwsA(anything),
    );
    addTearDown(() async => serverSession?.close());
  });
}
