// NetMesh — the encrypted session (Dart port of
// ts/src/secure-session.ts, matching pkg/secure + pkg/handshake).
//
// The HELLO/WELCOME/CHALLENGE/RESPONSE/READY/READY_ACK handshake runs
// in the clear; the X25519 key exchange binds the session key to the
// *expected* peer's signed card, so a relay that terminates the
// handshake is rejected. Afterwards every payload is sealed with
// XChaCha20-Poly1305 and every envelope passes the SPEC §11 rules.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'admission.dart';
import 'envelope.dart';
import 'identity.dart';
import 'secure.dart';
import 'transport.dart';

/// The envelope types the handshake uses.
const String typeHello = 'HELLO';
const String typeWelcome = 'WELCOME';
const String typeChallenge = 'CHALLENGE';
const String typeResponse = 'RESPONSE';
const String typeReady = 'READY';
const String typeReadyAck = 'READY_ACK';

/// The NetMesh-native feature bits in HELLO/WELCOME.
class HelloCapabilities {
  HelloCapabilities({
    this.storeAndForward = false,
    this.relay = false,
    this.delegation = false,
    this.skillExchange = false,
  });

  factory HelloCapabilities.fromJson(Map<String, dynamic>? j) =>
      HelloCapabilities(
        storeAndForward: j?['storeAndForward'] == true,
        relay: j?['relay'] == true,
        delegation: j?['delegation'] == true,
        skillExchange: j?['skillExchange'] == true,
      );

  bool storeAndForward;
  bool relay;
  bool delegation;
  bool skillExchange;

  Map<String, dynamic> toJson() => {
    'storeAndForward': storeAndForward,
    'relay': relay,
    'delegation': delegation,
    'skillExchange': skillExchange,
  };
}

/// Options for a session.
class SessionOpts {
  SessionOpts({
    required this.card,
    this.allowPlaintext = false,
    this.expectedPeer,
    this.cache,
  });

  /// The local agent's card. Required: the handshake exchanges cards.
  final AgentCard card;

  /// Permits a session with no session key, for a peer that does not
  /// support the key exchange. Without this, a peer that answers
  /// without an ephemeral key is an error rather than a silent
  /// downgrade to plaintext.
  final bool allowPlaintext;

  /// Pins the remote peer: rejects any other peer.
  final String? expectedPeer;

  /// The replay cache (SPEC §11.2). The mesh passes its own so a
  /// replay is caught whichever pooled connection it arrives on.
  final ReplayCache? cache;
}

/// Thrown when the peer did not agree to a session key.
class NoSessionKeyError implements Exception {
  @override
  String toString() => 'secure: the peer did not agree to a session key';
}

/// FrameChannel — a framed envelope channel with one reader. The
/// reader runs ahead of whoever asks for the next frame; a second
/// reader would drop buffered frames, so there is only ever one.
class FrameChannel {
  FrameChannel(this._stream);

  final NetStream _stream;
  final List<Envelope> _queue = [];
  final List<Completer<Envelope>> _waiters = [];
  Object? _failure;
  bool _started = false;

  void _start() {
    if (_started) return;
    _started = true;
    unawaited(_pump());
  }

  Future<void> _pump() async {
    try {
      for (;;) {
        final env = await readFrame(_stream);
        if (_waiters.isNotEmpty) {
          _waiters.removeAt(0).complete(env);
        } else {
          _queue.add(env);
        }
      }
    } catch (e) {
      _failure = e;
      while (_waiters.isNotEmpty) {
        _waiters.removeAt(0).completeError(e);
      }
    }
  }

  /// Reads the next envelope.
  Future<Envelope> read() async {
    _start();
    if (_queue.isNotEmpty) return _queue.removeAt(0);
    if (_failure != null) throw _failure!;
    final c = Completer<Envelope>();
    _waiters.add(c);
    return c.future;
  }

  /// Writes an envelope, signing it with the local keypair.
  Future<void> write(Envelope env, KeyPair kp) async {
    final sig = await signEnvelope(kp, env);
    await writeFrame(env.copyWith(signature: sig), _stream);
  }
}

/// Session — an encrypted envelope channel between two agents.
///
/// Every sent payload is encrypted; every received payload is
/// decrypted. The envelope header stays in the clear for routing.
/// Not safe for concurrent use: one reader and one writer at a time.
class Session {
  Session._(
    this._ch,
    this._stream,
    this._kp,
    this._sessionKey,
    this._remotePeer,
    this._peerCard,
    this._sessionIdentifier,
    this._cache,
  );

  final FrameChannel _ch;
  final NetStream _stream;
  final KeyPair _kp;
  final Uint8List? _sessionKey;
  final String _remotePeer;
  final AgentCard? _peerCard;
  final String _sessionIdentifier;
  final ReplayCache _cache;

  /// Runs the initiator side: HELLO/WELCOME with X25519, derives the
  /// session key, returns a Session that encrypts every payload.
  static Future<Session> dial(
    NetStream stream,
    KeyPair kp,
    String peer,
    SessionOpts opts,
  ) async {
    final ch = FrameChannel(stream);
    final result = await _runInitiator(ch, kp, opts.card, peer, opts);
    return Session._(
      ch,
      stream,
      kp,
      result.key,
      peer,
      result.card,
      result.sessionId,
      opts.cache ?? ReplayCache(),
    );
  }

  /// Runs the responder side: waits for HELLO, answers with its own
  /// ephemeral key when asked, derives the shared session key.
  static Future<Session> accept(
    NetStream stream,
    KeyPair kp,
    SessionOpts opts,
  ) async {
    final ch = FrameChannel(stream);
    final result = await _runResponder(ch, kp, opts.card, opts);
    // The session peer is the identity the handshake learned — the
    // initiator's signed card — not the transport's idea of who is
    // on the other end.
    var peer = stream.remotePeerId();
    if (result.card != null && result.card!.agentId.isNotEmpty) {
      peer = result.card!.agentId;
    }
    return Session._(
      ch,
      stream,
      kp,
      result.key,
      peer,
      result.card,
      result.sessionId,
      opts.cache ?? ReplayCache(),
    );
  }

  /// Whether the session encrypts its payloads.
  bool encrypted() => _sessionKey != null;

  /// The session key, or null for a plaintext session. Treat as a
  /// secret.
  Uint8List? key() => _sessionKey;

  /// The remote agent's peer id.
  String peer() => _remotePeer;

  /// The remote agent's card.
  AgentCard? card() => _peerCard;

  /// The handshake's session identifier.
  String sessionId() => _sessionIdentifier;

  /// Writes an envelope, encrypting its payload. The envelope is
  /// signed *after* encryption, so the signature covers the
  /// ciphertext.
  Future<void> send(Envelope env) async {
    var out = env;
    final key = _sessionKey;
    if (key != null) {
      final plaintext = Uint8List.fromList(
        utf8.encode(jsonEncode(out.payload)),
      );
      final payload = sealPayload(key, plaintext, _headerOf(out));
      out = out.copyWith(payload: payload.toJson());
    }
    await _ch.write(out, _kp);
  }

  /// Reads an envelope and decrypts its payload. A plaintext envelope
  /// on an encrypted session is an error. The envelope must pass the
  /// SPEC §11 rules first: signature (§11.1), freshness and dedup
  /// (§11.2).
  Future<Envelope> recv() async {
    var env = await _ch.read();
    // The envelope has to come from the peer this session is with.
    if (_remotePeer.isNotEmpty &&
        env.from.isNotEmpty &&
        env.from != _remotePeer) {
      throw StateError(
        'secure: envelope from "${env.from}", session peer is "$_remotePeer"',
      );
    }
    // §11.1: the signature covers the ciphertext — check before
    // decrypting.
    final signature = await checkSignature(env);
    if (signature != SignatureVerdict.ok) throw signatureError(signature);
    final key = _sessionKey;
    if (key != null) {
      final raw = env.payload;
      if (raw is! Map<String, dynamic> ||
          raw['ct'] == null ||
          raw['nonce'] == null ||
          raw['alg'] == null) {
        throw StateError(
          'secure: expected an encrypted payload, got "${env.type}"',
        );
      }
      final payload = EncryptedPayload.fromJson(raw);
      final plaintext = openPayload(key, payload, _headerOf(env));
      final text = utf8.decode(plaintext);
      try {
        env = env.copyWith(payload: jsonDecode(text));
      } catch (_) {
        env = env.copyWith(payload: text);
      }
    }
    // §11.2: fresh timestamp, unseen id.
    final verdict = check(
      AdmissionEnvelope(type: env.type, id: env.id, ts: env.ts),
      null,
      _cache,
    );
    if (verdict != Verdict.ok) throw admissionError(verdict);
    return env;
  }

  /// How the replay cache is doing.
  ({int replays, int fresh, int size}) replayStats() => _cache.stats();

  /// Closes the underlying stream.
  Future<void> close() => _stream.close();
}

/// An isolated agent: owns its connection, reader task and inbox.
/// Nothing is shared between agents.
class Agent {
  Agent._(this._session) {
    unawaited(_pump());
  }

  final Session _session;
  final List<Envelope> _inbox = [];
  final List<Completer<Envelope>> _waiters = [];
  bool _closed = false;
  Object? _failure;

  /// Starts an agent on a connection the caller already has.
  static Future<Agent> connect(
    NetStream stream,
    KeyPair kp,
    String peer,
    SessionOpts opts,
  ) async => Agent._(await Session.dial(stream, kp, peer, opts));

  /// Starts an agent on a connection the caller already has.
  static Future<Agent> accept(
    NetStream stream,
    KeyPair kp,
    SessionOpts opts,
  ) async => Agent._(await Session.accept(stream, kp, opts));

  /// The reader task: reads envelopes and files them in the inbox.
  Future<void> _pump() async {
    try {
      for (;;) {
        final env = await _session.recv();
        if (_waiters.isNotEmpty) {
          _waiters.removeAt(0).complete(env);
        } else {
          _inbox.add(env);
        }
      }
    } catch (e) {
      _failure = e;
      _closed = true;
      while (_waiters.isNotEmpty) {
        _waiters.removeAt(0).completeError(e);
      }
    }
  }

  /// Sends an envelope, encrypted and signed.
  Future<void> send(Envelope env) => _session.send(env);

  /// Waits for the next envelope.
  Future<Envelope> recv() {
    if (_inbox.isNotEmpty) return Future.value(_inbox.removeAt(0));
    if (_failure != null) return Future.error(_failure!);
    if (_closed) {
      return Future.error(
        StateError('secure: the agent\'s peer closed the connection'),
      );
    }
    final c = Completer<Envelope>();
    _waiters.add(c);
    return c.future;
  }

  /// Closes the agent.
  Future<void> close() async {
    _closed = true;
    await _session.close();
  }

  /// The remote agent's peer id.
  String peer() => _session.peer();

  /// The handshake's session identifier.
  String sessionId() => _session.sessionId();

  /// The remote agent's card, from the handshake.
  AgentCard? card() => _session.card();

  /// Whether the session encrypts its payloads.
  bool encrypted() => _session.encrypted();

  /// How many envelopes are waiting in the inbox.
  int inboxSize() => _inbox.length;
}

/// The header fields the AAD is built from.
EnvelopeHeader _headerOf(Envelope env) =>
    EnvelopeHeader(type: env.type, from: env.from, to: env.to, id: env.id);

/// The initiator's half of the handshake.
Future<({String sessionId, AgentCard? card, Uint8List? key})> _runInitiator(
  FrameChannel ch,
  KeyPair kp,
  AgentCard card,
  String remote,
  SessionOpts opts,
) async {
  final self = peerIdFromPublicKey(kp.pub);
  final expected = opts.expectedPeer ?? remote;

  // 1. HELLO.
  final nonce = bytesToHex(randomBytes(16));
  final eph = await generateEphemeral();
  await ch.write(
    newEnvelope(
      type: typeHello,
      from: self,
      to: expected,
      payload: {
        'version': '',
        'card': card.toJson(),
        'protocols': null,
        'caps': HelloCapabilities().toJson(),
        'transports': null,
        'nonce': nonce,
        'ephemeral': base64.encode(eph.pub),
      },
    ),
    kp,
  );

  // 2. WELCOME — signed, from the expected peer, with its card.
  final welcomeEnv = await ch.read();
  if (welcomeEnv.type != typeWelcome) {
    throw StateError('handshake: expected WELCOME, got "${welcomeEnv.type}"');
  }
  await _verifyPeerEnvelope(welcomeEnv);
  if (welcomeEnv.from != expected) {
    throw StateError(
      'handshake: WELCOME from "${welcomeEnv.from}", expected peer "$expected"',
    );
  }
  final welcomeRaw = welcomeEnv.payload;
  if (welcomeRaw is! Map<String, dynamic>) {
    throw StateError('handshake: WELCOME payload is not an object');
  }
  final welcome = _WelcomePayload.fromJson(welcomeRaw);
  if (welcome.status != 'accepted') {
    throw StateError('handshake: rejected: ${welcome.reason ?? ''}');
  }
  if (welcome.peerNonce != nonce) {
    throw StateError('handshake: nonce mismatch in WELCOME');
  }
  if (welcome.cardJson == null) {
    throw StateError('handshake: WELCOME missing card');
  }
  final welcomeCard = AgentCard.fromJson(welcome.cardJson!);
  if (!await verifyCard(welcomeCard)) {
    throw StateError('handshake: card verify failed');
  }
  if (welcomeCard.agentId != expected) {
    throw StateError(
      'handshake: WELCOME card is for "${welcomeCard.agentId}", expected peer "$expected"',
    );
  }

  // The key exchange, bound to the *expected* peer's static key.
  Uint8List? key;
  if (welcome.ephemeral != null && welcome.ephemeral!.isNotEmpty) {
    final remoteEph = base64.decode(welcome.ephemeral!);
    final shared = await sharedSecret(eph.priv, remoteEph);
    final remoteStatic = publicKeyFromPeerId(expected);
    key = await sessionKey(kp.pub, remoteStatic, shared);
  }
  if (key == null && !opts.allowPlaintext) {
    throw NoSessionKeyError();
  }

  // 3. CHALLENGE.
  final chal = bytesToHex(randomBytes(16));
  await ch.write(
    newEnvelope(
      type: typeChallenge,
      from: self,
      to: welcomeCard.agentId,
      payload: {'payload': chal, 'issuedAt': newRfc3339()},
    ),
    kp,
  );

  // 4. RESPONSE — sha256(responderPeerID + challenge).
  final responseEnv = await ch.read();
  if (responseEnv.type != typeResponse) {
    throw StateError('handshake: expected RESPONSE, got "${responseEnv.type}"');
  }
  final responseRaw = responseEnv.payload;
  if (responseRaw is! Map<String, dynamic>) {
    throw StateError('handshake: RESPONSE payload is not an object');
  }
  final digest = responseRaw['digest'] as String? ?? '';
  final expectedDigest = crypto.sha256
      .convert(utf8.encode('${welcomeCard.agentId}$chal'))
      .toString();
  if (digest != expectedDigest) {
    throw StateError('handshake: response digest mismatch');
  }

  // 5. READY.
  final sessionId = bytesToHex(randomBytes(16));
  await ch.write(
    newEnvelope(
      type: typeReady,
      from: self,
      to: welcomeCard.agentId,
      payload: {'sessionId': sessionId, 'topics': <String>[]},
    ),
    kp,
  );

  // 6. READY_ACK.
  final ackEnv = await ch.read();
  if (ackEnv.type != typeReadyAck) {
    throw StateError('handshake: expected READY_ACK, got "${ackEnv.type}"');
  }
  final ackRaw = ackEnv.payload;
  if (ackRaw is! Map<String, dynamic>) {
    throw StateError('handshake: READY_ACK payload is not an object');
  }
  if (ackRaw['sessionId'] != sessionId) {
    throw StateError('handshake: session id mismatch');
  }
  return (sessionId: sessionId, card: welcomeCard, key: key);
}

class _WelcomePayload {
  _WelcomePayload.fromJson(Map<String, dynamic> j)
    : status = j['status'] as String? ?? '',
      reason = j['reason'] as String?,
      peerNonce = j['peerNonce'] as String? ?? '',
      ephemeral = j['ephemeral'] as String?,
      cardJson = j['card'] is Map<String, dynamic>
          ? j['card'] as Map<String, dynamic>
          : null;

  final String status;
  final String? reason;
  final String peerNonce;
  final String? ephemeral;
  final Map<String, dynamic>? cardJson;
}

/// The responder's half of the handshake.
Future<({String sessionId, AgentCard? card, Uint8List? key})> _runResponder(
  FrameChannel ch,
  KeyPair kp,
  AgentCard card,
  SessionOpts opts,
) async {
  final self = peerIdFromPublicKey(kp.pub);

  // 1. receive HELLO.
  final helloEnv = await ch.read();
  if (helloEnv.type != typeHello) {
    throw StateError('handshake: expected HELLO, got "${helloEnv.type}"');
  }
  final helloRaw = helloEnv.payload;
  if (helloRaw is! Map<String, dynamic>) {
    throw StateError('handshake: HELLO payload is not an object');
  }
  final helloCardRaw = helloRaw['card'];
  if (helloCardRaw is! Map<String, dynamic>) {
    throw StateError('handshake: HELLO missing card');
  }
  final helloCard = AgentCard.fromJson(helloCardRaw);
  // The peer as the initiator claimed it, authenticated by the
  // HELLO's signature below.
  final peer = helloEnv.from;
  final helloNonce = helloRaw['nonce'] as String? ?? '';
  final helloEphemeral = helloRaw['ephemeral'] as String?;

  if (!await verifyCard(helloCard)) {
    await _sendRejected(
      ch,
      kp,
      peer,
      'bad_card',
      'the peer card did not verify',
    );
    throw StateError('handshake: peer card did not verify');
  }
  try {
    await _verifyPeerEnvelope(helloEnv);
  } catch (e) {
    await _sendRejected(
      ch,
      kp,
      peer,
      'bad_signature',
      'the HELLO did not verify',
    );
    rethrow;
  }
  if (helloEnv.to.isNotEmpty && helloEnv.to != self) {
    await _sendRejected(
      ch,
      kp,
      peer,
      'bad_addressee',
      'HELLO addressed to "${helloEnv.to}"',
    );
    throw StateError(
      'handshake: HELLO addressed to "${helloEnv.to}", expected "$self"',
    );
  }
  if (opts.expectedPeer != null &&
      opts.expectedPeer!.isNotEmpty &&
      peer != opts.expectedPeer) {
    await _sendRejected(ch, kp, peer, 'unexpected_peer', 'HELLO from "$peer"');
    throw StateError(
      'handshake: HELLO from "$peer", expected peer "${opts.expectedPeer}"',
    );
  }

  // 2. send WELCOME (accepted), with the responder's ephemeral when
  // the initiator asked for one.
  final myNonce = bytesToHex(randomBytes(16));
  String? ephB64;
  Uint8List? ephPriv;
  if (helloEphemeral != null && helloEphemeral.isNotEmpty) {
    final eph = await generateEphemeral();
    ephPriv = eph.priv;
    ephB64 = base64.encode(eph.pub);
  }
  await ch.write(
    newEnvelope(
      type: typeWelcome,
      from: self,
      to: helloCard.agentId,
      payload: {
        'card': card.toJson(),
        'version': '',
        'protocols': null,
        'caps': HelloCapabilities().toJson(),
        'transports': null,
        'status': 'accepted',
        'peerNonce': helloNonce,
        'nonce': myNonce,
        'ephemeral': ?ephB64,
      },
    ),
    kp,
  );

  // Both ephemerals known: derive the session key.
  Uint8List? key;
  if (ephPriv != null && helloEphemeral != null && helloEphemeral.isNotEmpty) {
    final shared = await sharedSecret(ephPriv, base64.decode(helloEphemeral));
    final remoteStatic = publicKeyFromPeerId(peer);
    key = await sessionKey(kp.pub, remoteStatic, shared);
  }

  // 3. receive CHALLENGE.
  final challengeEnv = await ch.read();
  if (challengeEnv.type != typeChallenge) {
    throw StateError(
      'handshake: expected CHALLENGE, got "${challengeEnv.type}"',
    );
  }
  final challengeRaw = challengeEnv.payload;
  if (challengeRaw is! Map<String, dynamic>) {
    throw StateError('handshake: CHALLENGE payload is not an object');
  }
  final challenge = challengeRaw['payload'] as String? ?? '';

  // 4. send RESPONSE — sha256(self + challenge).
  final digest = crypto.sha256
      .convert(utf8.encode('$self$challenge'))
      .toString();
  await ch.write(
    newEnvelope(
      type: typeResponse,
      from: self,
      to: helloCard.agentId,
      payload: {'digest': digest},
    ),
    kp,
  );

  // 5. receive READY.
  final readyEnv = await ch.read();
  if (readyEnv.type != typeReady) {
    throw StateError('handshake: expected READY, got "${readyEnv.type}"');
  }
  final readyRaw = readyEnv.payload;
  if (readyRaw is! Map<String, dynamic>) {
    throw StateError('handshake: READY payload is not an object');
  }
  final sessionId = readyRaw['sessionId'] as String? ?? '';

  // 6. send READY_ACK.
  await ch.write(
    newEnvelope(
      type: typeReadyAck,
      from: self,
      to: helloCard.agentId,
      payload: {'sessionId': sessionId},
    ),
    kp,
  );
  return (sessionId: sessionId, card: helloCard, key: key);
}

/// Sends a rejection: a WELCOME with status "rejected".
Future<void> _sendRejected(
  FrameChannel ch,
  KeyPair kp,
  String peer,
  String code,
  String reason,
) async {
  await ch.write(
    newEnvelope(
      type: typeWelcome,
      from: peerIdFromPublicKey(kp.pub),
      to: peer,
      payload: {
        'card': null,
        'version': '',
        'protocols': null,
        'caps': HelloCapabilities().toJson(),
        'transports': null,
        'status': 'rejected',
        'reason': '$code: $reason',
        'peerNonce': '',
        'nonce': bytesToHex(randomBytes(16)),
      },
    ),
    kp,
  );
}

/// Checks that an envelope really came from the peer it claims to
/// come from: the peer id is the hex of the public key that made the
/// signature.
Future<void> _verifyPeerEnvelope(Envelope env) async {
  if ((env.signature ?? '').isEmpty) {
    throw StateError('handshake: missing signature');
  }
  final Uint8List pub;
  try {
    pub = publicKeyFromPeerId(env.from);
  } catch (e) {
    throw StateError('handshake: bad peer id: $e');
  }
  if (!await verifyEnvelope(pub, env)) {
    throw StateError('handshake: signature verification failed');
  }
}
