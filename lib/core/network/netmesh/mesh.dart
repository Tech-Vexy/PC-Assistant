// NetMesh — the mesh (Dart port of ts/src/mesh.ts).
//
// A mesh participant is six things wired together by hand: an
// identity, a listener, an advertisement, a peer table, a session
// and a dispatcher. The mesh owns all six:
//
//   final m = await mesh(name: 'researcher', capabilities: ['summarise'], handler: h);
//   final reply = await m.call(peerId, 'summarise', {'text': '...'});
//
// The wire format is the one the other SDKs speak: a SKILL_REQUEST
// envelope goes out, a SKILL_RESPONSE comes back, the payload
// encrypted with XChaCha20-Poly1305 over the handshake's session key.
//
// The seven rules: the peer table is a hint and the card is the
// fact; a request is answered exactly once; the reply carries the
// request's id; the payload is encrypted; the envelope is signed;
// a pinned peer is refused; the mesh does not swallow errors.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'admission.dart';
import 'dnssd.dart' show multicastPort;
import 'envelope.dart';
import 'identity.dart';
import 'mdns_responder.dart';
import 'secure.dart';
import 'secure_session.dart';
import 'transport.dart';

/// The envelope type of a skill request.
const String typeSkillRequest = 'SKILL_REQUEST';

/// The envelope type of a skill response.
const String typeSkillResponse = 'SKILL_RESPONSE';

/// The default display name on the card.
const String defaultName = 'netmesh-agent';

/// The default app protocols the agent speaks.
const List<String> defaultProtocols = ['netmesh/1.0'];

/// The default call deadline, in milliseconds.
const int defaultDeadlineMs = 10000;

/// The default number of connections the pool holds for one peer.
const int defaultMaxConnsPerPeer = 4;

/// The default idle timeout, in milliseconds.
const int defaultIdleTimeoutMs = 60000;

/// How often the janitor sweeps the pool, in milliseconds.
const int janitorIntervalMs = 1000;

/// The default host to listen on.
const String defaultHost = '0.0.0.0';

/// What the handler is given.
class Request {
  Request({
    required this.peer,
    required this.skill,
    required this.params,
    required this.requestId,
    required this.sessionId,
    required this.deadline,
  });

  /// The peer id of the caller.
  final String peer;

  /// The skill id that was asked for.
  final String skill;

  /// The parameters.
  final Map<String, dynamic> params;

  /// The id to echo in the reply.
  final String requestId;

  /// The session the request arrived on.
  final String sessionId;

  /// When the caller stops waiting, as an RFC 3339 timestamp.
  final String deadline;
}

/// The handler. May be synchronous or asynchronous.
typedef SkillHandler = FutureOr<Map<String, dynamic>> Function(Request request);

/// The options a mesh is built with.
class MeshOptions {
  MeshOptions({
    this.name,
    this.capabilities,
    this.protocols,
    this.handler,
    this.key,
    this.keyPath,
    this.port,
    this.host,
    this.advertise = true,
    this.expectedPeer,
    this.authorize,
    this.deadline,
    this.maxConnsPerPeer,
    this.idleTimeout,
    this.disablePool = false,
    this.gate,
    this.mdnsPort,
  });

  /// The display name on the card.
  final String? name;

  /// The skill ids the agent offers.
  final List<String>? capabilities;

  /// The app protocols it speaks.
  final List<String>? protocols;

  /// The request handler.
  final SkillHandler? handler;

  /// The keypair to use. A fresh one is generated without it.
  final KeyPair? key;

  /// A keypair loaded from a file when [key] is null. The file holds
  /// the 64-byte wire form (seed || pub), a bare 32-byte seed, or
  /// either hex-encoded as text.
  final String? keyPath;

  /// The TCP port to listen on. Zero means the OS picks one.
  final int? port;

  /// The address to listen on.
  final String? host;

  /// Whether to run the DNS-SD responder.
  final bool advertise;

  /// Refuse any peer but this one.
  final String? expectedPeer;

  /// An optional policy deciding whether a peer may call a skill.
  /// Throwing refuses the call; the message is what the peer is told.
  final FutureOr<void> Function(String peerId, String skill)? authorize;

  /// How long a call waits, in milliseconds.
  final int? deadline;

  /// How many connections the pool holds for one peer.
  final int? maxConnsPerPeer;

  /// How long an unused connection is kept, in milliseconds.
  final int? idleTimeout;

  /// Open a fresh connection for every call and close it afterwards.
  final bool disablePool;

  /// The capability gate the mesh consults before dispatching.
  final CapabilityGate? gate;

  /// The UDP port the DNS-SD responder binds.
  final int? mdnsPort;
}

/// Serializes the writes on one session: a frame is a length prefix
/// and a body in two writes, so concurrent sends must take turns.
class _SendQueue {
  Future<void> _tail = Future.value();

  Future<void> send(Future<void> Function() fn) {
    final next = _tail.then((_) => fn(), onError: (_) => fn());
    _tail = next.then((_) {}, onError: (_) {});
    return next;
  }
}

/// A connection to a peer that the pool keeps.
class _PooledConn {
  _PooledConn({required this.peer, required this.session, required this.pooled})
    : lastUsed = DateTime.now().millisecondsSinceEpoch;

  final String peer;
  final Session session;
  int lastUsed;
  final bool pooled;
}

/// The pool of connections to the peers.
class _ConnPool {
  _ConnPool({
    required this._dial,
    required int maxConnsPerPeer,
    required int idleTimeout,
    required bool disablePool,
  }) : _maxConns = maxConnsPerPeer > 0
           ? maxConnsPerPeer
           : defaultMaxConnsPerPeer,
       _idleTimeout = idleTimeout > 0 ? idleTimeout : defaultIdleTimeoutMs,
       _disabled = disablePool;

  final Future<Session> Function(String peer, int deadlineAt) _dial;
  final int _maxConns;
  final int _idleTimeout;
  final bool _disabled;
  final Map<String, _PeerPool> _peers = {};
  final Set<_PooledConn> _all = {};
  bool _closed = false;

  /// Takes a connection to the peer: idle first, then a new one under
  /// the cap, else waits for one to come free up to the deadline.
  Future<_PooledConn> acquire(String peer, int deadlineAt) async {
    if (_disabled) return _open(peer, deadlineAt);
    while (true) {
      if (_closed) throw StateError('mesh: the mesh is closed');
      final pp = _peerPool(peer);
      if (pp.idle.isNotEmpty) return pp.idle.removeLast();
      if (pp.live < _maxConns) {
        pp.live++;
        try {
          return await _open(peer, deadlineAt);
        } catch (_) {
          pp.live--;
          _nudge(peer);
          rethrow;
        }
      }
      await _waitFor(peer, pp, deadlineAt);
    }
  }

  /// Puts a connection back: healthy ones idle for reuse, broken ones
  /// are closed.
  Future<void> release(_PooledConn conn, bool healthy) async {
    final keep = !_closed && healthy && conn.pooled;
    final pp = _peers[conn.peer];
    if (!keep) {
      final tracked = _all.remove(conn);
      if (tracked && conn.pooled && pp != null) pp.live--;
      try {
        await conn.session.close();
      } catch (_) {}
      _nudge(conn.peer);
      return;
    }
    conn.lastUsed = DateTime.now().millisecondsSinceEpoch;
    (pp ?? _peerPool(conn.peer)).idle.add(conn);
    _nudge(conn.peer);
  }

  /// Opens a connection and runs the handshake.
  Future<_PooledConn> _open(String peer, int deadlineAt) async {
    final session = await _dial(peer, deadlineAt);
    final conn = _PooledConn(peer: peer, session: session, pooled: !_disabled);
    if (_closed) {
      try {
        await session.close();
      } catch (_) {}
      throw StateError('mesh: the mesh is closed');
    }
    _all.add(conn);
    return conn;
  }

  /// Closes connections idle for too long.
  Future<void> sweep(int now) async {
    if (_idleTimeout <= 0) return;
    final stale = <_PooledConn>[];
    for (final pp in _peers.values) {
      final kept = <_PooledConn>[];
      for (final conn in pp.idle) {
        if (now - conn.lastUsed > _idleTimeout) {
          stale.add(conn);
          pp.live--;
          _all.remove(conn);
        } else {
          kept.add(conn);
        }
      }
      pp.idle = kept;
    }
    for (final conn in stale) {
      try {
        await conn.session.close();
      } catch (_) {}
      _nudge(conn.peer);
    }
  }

  /// Closes every connection, idle and busy.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final all = _all.toList();
    final waiters = <void Function()>[];
    for (final pp in _peers.values) {
      waiters.addAll(pp.waiters);
    }
    _all.clear();
    _peers.clear();
    for (final conn in all) {
      try {
        await conn.session.close();
      } catch (_) {}
    }
    for (final waiter in waiters) {
      waiter();
    }
  }

  /// How many connections the pool holds for a peer.
  int conns(String peer) => _peers[peer]?.live ?? 0;

  _PeerPool _peerPool(String peer) =>
      _peers.putIfAbsent(peer, () => _PeerPool());

  Future<void> _waitFor(String peer, _PeerPool pp, int deadlineAt) {
    final remaining = deadlineAt - DateTime.now().millisecondsSinceEpoch;
    if (remaining <= 0) {
      return Future.error(
        StateError('mesh: no connection to $peer before the deadline'),
      );
    }
    final c = Completer<void>();
    void wake() {
      if (!c.isCompleted) c.complete();
    }

    final timer = Timer(Duration(milliseconds: remaining), () {
      pp.waiters.remove(wake);
      if (!c.isCompleted) {
        c.completeError(
          StateError('mesh: no connection to $peer before the deadline'),
        );
      }
    });
    c.future.then((_) => timer.cancel(), onError: (_) => timer.cancel());
    pp.waiters.add(wake);
    return c.future;
  }

  void _nudge(String peer) {
    final pp = _peers[peer];
    if (pp == null || pp.waiters.isEmpty) return;
    pp.waiters.removeAt(0)();
  }
}

class _PeerPool {
  List<_PooledConn> idle = [];
  int live = 0;
  final List<void Function()> waiters = [];
}

/// Mesh — an agent that joins a mesh.
class Mesh {
  Mesh(MeshOptions options) : _opts = options {
    _handler = options.handler;
    deadline = options.deadline ?? defaultDeadlineMs;
    _gate = options.gate ?? CapabilityGate();

    // KeyPair generation and keyPath loading are async; construction
    // is deferred to [_init] via [start]/[serve].
    _pendingKey = options.key;

    _pool = _ConnPool(
      dial: (peer, deadlineAt) => _connect(peer, deadlineAt),
      maxConnsPerPeer: options.maxConnsPerPeer ?? defaultMaxConnsPerPeer,
      idleTimeout: options.idleTimeout ?? defaultIdleTimeoutMs,
      disablePool: options.disablePool,
    );
  }

  final MeshOptions _opts;
  late KeyPair kp;
  late AgentCard card;
  late String peerId;
  late final _ConnPool _pool;

  KeyPair? _pendingKey;
  SkillHandler? _handler;

  /// How long a call waits, in milliseconds. Plain property: change
  /// it between calls.
  late int deadline;

  /// The DNS-SD responder, when the mesh is advertising.
  Responder? responder;

  /// The mesh's replay cache: one per mesh, not per session — the
  /// pool holds several connections to the same peer.
  final ReplayCache _cache = ReplayCache();

  /// The capability gate (SPEC §11.5). Never null.
  late final CapabilityGate _gate;

  final Map<String, String> _peerTable = {};
  final Map<String, List<Completer<String>>> _waiters = {};
  final Map<Agent, _SendQueue> _sendQueues = {};
  final Set<Future<void>> _pending = {};
  Timer? _janitor;
  TcpListener? _listener;
  bool _serving = false;
  bool _closed = false;
  bool _started = false;

  /// Initializes the identity and card. Called by [start]/[serve].
  Future<void> _init() async {
    if (_started) return;
    _started = true;
    kp = _pendingKey ?? await _loadKey();
    _pendingKey = null;
    peerId = peerIdFromPublicKey(kp.pub);
    card = await newAgentCard(
      kp,
      CardOpts(
        displayName: _opts.name ?? defaultName,
        capabilities: _opts.capabilities,
        supportedProtocols: _opts.protocols ?? defaultProtocols,
      ),
    );
    _janitor = Timer.periodic(
      const Duration(milliseconds: janitorIntervalMs),
      (_) => unawaited(_pool.sweep(DateTime.now().millisecondsSinceEpoch)),
    );
  }

  /// Loads the identity: an explicit key, else the file at
  /// [MeshOptions.keyPath], else a freshly generated keypair.
  Future<KeyPair> _loadKey() async {
    final path = _opts.keyPath;
    if (path == null) return KeyPair.generate();
    final raw = await File(path).readAsBytes();
    try {
      return await KeyPair.fromBytes(raw);
    } on ArgumentError {
      // Fall through: the file may hold hex text, not raw bytes.
    }
    final text = utf8.decode(raw, allowMalformed: true).trim();
    return KeyPair.fromBytes(hexToBytes(text));
  }

  // ----- the peer table ------------------------------------------------------

  /// Files a peer under an address. The table is a hint; the card,
  /// verified in the handshake, is the fact.
  void addPeer(String peerId, String address) {
    _peerTable[peerId] = address;
    final waiting = _waiters.remove(peerId);
    if (waiting == null) return;
    for (final c in waiting) {
      if (!c.isCompleted) c.complete(address);
    }
  }

  /// The address a peer is filed under, if any.
  String? peerAddress(String peerId) => _peerTable[peerId];

  /// The peers the table knows about.
  List<String> peers() => _peerTable.keys.toList();

  /// How many connections the mesh holds for a peer.
  int connections(String peerId) => _pool.conns(peerId);

  // ----- serving --------------------------------------------------------------

  /// Starts the listener and the advertisement.
  Future<Mesh> serve() async {
    if (_serving) return this;
    if (_closed) throw StateError('mesh: the mesh is closed');
    await _init();
    _serving = true;

    final sessionOpts = SessionOpts(
      card: card,
      cache: _cache,
      expectedPeer: _opts.expectedPeer,
    );
    _listener = await TcpListener.bind(
      host: _opts.host ?? defaultHost,
      port: _opts.port ?? 0,
      localPeerId: peerId,
      onConnect: (stream) {
        unawaited(_acceptStream(stream, sessionOpts));
      },
    );

    if (_opts.advertise) {
      responder = Responder(
        ResponderOptions(
          peerId: peerId,
          port: _listener!.boundPort,
          capabilities: card.capabilities,
          protocols: card.supportedProtocols,
          host: _opts.host ?? defaultHost,
          mdnsPort: _opts.mdnsPort ?? multicastPort,
          multicast: true,
          onPeer: addPeer,
        ),
      );
      await responder!.start();
    }
    return this;
  }

  Future<void> _acceptStream(NetStream stream, SessionOpts sessionOpts) async {
    Agent agent;
    try {
      agent = await Agent.accept(stream, kp, sessionOpts);
    } catch (_) {
      // A handshake that fails is not fatal: the peer may be
      // somebody else, or an older version.
      try {
        await stream.close();
      } catch (_) {}
      return;
    }
    unawaited(_onAgent(agent));
  }

  /// Starts the mesh serving. Equivalent to `mesh()` in the TS SDK.
  Future<Mesh> start() => serve();

  /// The port the transport is listening on.
  int port() => _listener?.boundPort ?? (_opts.port ?? 0);

  /// The address the transport is listening on, as "host:port".
  String address() => '${_opts.host ?? defaultHost}:${port()}';

  /// Stops everything: the advertisement, the listener, the pool.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _janitor?.cancel();
    _janitor = null;
    final r = responder;
    responder = null;
    if (r != null) await r.close();
    final l = _listener;
    _listener = null;
    if (l != null) await l.close();
    await _pool.close();
    // Handlers still running get their chance to finish.
    await Future.wait(_pending.toList(), eagerError: false);
  }

  // ----- calling ---------------------------------------------------------------

  /// Calls a skill on a peer and waits for the answer.
  Future<Map<String, dynamic>> call(
    String peer,
    String skill, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (_closed) throw StateError('mesh: the mesh is closed');
    if (!_started) {
      throw StateError('mesh: call start() before call()');
    }
    final deadlineAt = DateTime.now().millisecondsSinceEpoch + deadline;
    final conn = await _pool.acquire(peer, deadlineAt);
    var healthy = false;
    try {
      final requestId = newId();
      await conn.session.send(
        newEnvelope(
          type: typeSkillRequest,
          from: peerId,
          to: peer,
          sessionId: conn.session.sessionId(),
          payload: {
            'skillId': skill,
            'params': params,
            'requestId': requestId,
            'deadline': newRfc3339(
              DateTime.fromMillisecondsSinceEpoch(deadlineAt, isUtc: true),
            ),
          },
        ),
      );
      final reply = await _awaitResponse(conn.session, requestId, deadlineAt);
      healthy = true;
      final error = reply['error'];
      if (error is String && error.isNotEmpty) throw StateError(error);
      final result = reply['result'];
      return result is Map
          ? Map<String, dynamic>.from(result)
          : <String, dynamic>{};
    } finally {
      await _pool.release(conn, healthy);
    }
  }

  /// Opens a connection to a peer: the address comes from the peer
  /// table, and the peer may have to be waited for.
  Future<Session> _connect(String peer, int deadlineAt) async {
    final address = await _waitForPeer(peer, deadlineAt);
    return _dial(peer, address, deadlineAt);
  }

  /// Waits for the peer to turn up in the peer table.
  Future<String> _waitForPeer(String peerId, int deadlineAt) {
    final known = _peerTable[peerId];
    if (known != null) return Future.value(known);
    final remaining = deadlineAt - DateTime.now().millisecondsSinceEpoch;
    if (remaining <= 0) {
      return Future.error(
        StateError('mesh: no address for peer "$peerId" after ${deadline}ms'),
      );
    }
    final c = Completer<String>();
    final timer = Timer(Duration(milliseconds: remaining), () {
      final waiting = _waiters[peerId];
      if (waiting != null) {
        waiting.remove(c);
        if (waiting.isEmpty) _waiters.remove(peerId);
      }
      if (!c.isCompleted) {
        c.completeError(
          StateError('mesh: no address for peer "$peerId" after ${deadline}ms'),
        );
      }
    });
    c.future.then((_) => timer.cancel(), onError: (_) => timer.cancel());
    _waiters.putIfAbsent(peerId, () => []).add(c);
    return c.future;
  }

  /// Opens a session to a peer.
  Future<Session> _dial(String peer, String address, int deadlineAt) async {
    final parts = _splitAddress(address);
    final remaining = deadlineAt - DateTime.now().millisecondsSinceEpoch;
    final NetStream stream;
    try {
      stream = await dialTcp(
        parts.host,
        parts.port,
        localPeerId: peerId,
        remotePeerId: peer,
        timeout: Duration(milliseconds: remaining > 0 ? remaining : 1),
      );
    } catch (e) {
      _peerTable.remove(peer);
      rethrow;
    }
    try {
      return await Session.dial(
        stream,
        kp,
        peer,
        SessionOpts(
          card: card,
          expectedPeer: _opts.expectedPeer,
          cache: _cache,
        ),
      );
    } catch (e) {
      try {
        await stream.close();
      } catch (_) {}
      _peerTable.remove(peer);
      rethrow;
    }
  }

  /// Waits for the reply that answers the request.
  Future<Map<String, dynamic>> _awaitResponse(
    Session session,
    String requestId,
    int deadlineAt,
  ) async {
    final remaining = deadlineAt - DateTime.now().millisecondsSinceEpoch;
    final timeout = Completer<Envelope>();
    final timer = Timer(
      Duration(milliseconds: remaining > 0 ? remaining : 1),
      () {
        if (!timeout.isCompleted) {
          timeout.completeError(
            StateError('mesh: the call timed out after ${deadline}ms'),
          );
        }
      },
    );
    try {
      while (true) {
        final env = await Future.any([session.recv(), timeout.future]);
        if (env.type != typeSkillResponse) continue;
        final payload = env.payload;
        if (payload is! Map) continue;
        if (payload['requestId'] != requestId) continue;
        return Map<String, dynamic>.from(payload);
      }
    } finally {
      timer.cancel();
    }
  }

  // ----- the dispatcher ---------------------------------------------------------

  /// Reads one session and dispatches what arrives on it.
  Future<void> _onAgent(Agent agent) async {
    _recordCapabilities(agent);
    try {
      while (true) {
        final env = await agent.recv();
        if (env.type != typeSkillRequest) continue;
        // The handler runs on its own task so the session keeps
        // reading meanwhile.
        final task = _dispatch(agent, env);
        _pending.add(task);
        task.whenComplete(() => _pending.remove(task));
      }
    } catch (_) {
      // The connection is gone.
    } finally {
      try {
        await agent.close();
      } catch (_) {}
    }
  }

  /// Decides whether a request is answered: address, gate, card
  /// ceiling, then the authorizer.
  Future<void> _admit(Envelope env, String peerId, String skill) async {
    if (!addressedToUs(env.to, this.peerId)) {
      throw StateError(
        'mesh: the envelope is addressed to ${env.to}, not to this mesh',
      );
    }
    if (!_gate.allow(peerId, env.type)) {
      throw StateError(
        'mesh: $peerId holds no capability for ${env.type}: $errNoCapability',
      );
    }
    _admitSkill(skill);
    final authorize = _opts.authorize;
    if (authorize == null) return;
    try {
      await authorize(peerId, skill);
    } catch (e) {
      throw StateError(
        'mesh: $peerId is not allowed to call "$skill": ${_errorMessage(e)}',
      );
    }
  }

  /// Notes what a peer offers, from its verified signed card.
  void _recordCapabilities(Agent agent) {
    final card = agent.card();
    if (card == null) return;
    _gate.recordCapabilities(agent.peer(), card.capabilities);
  }

  /// The mesh's capability gate (SPEC §11.5).
  CapabilityGate gate() => _gate;

  /// How the mesh's replay cache is doing.
  ({int replays, int fresh, int size}) replayStats() => _cache.stats();

  /// Refuses a skill the mesh does not advertise.
  void _admitSkill(String skill) {
    final offered = card.capabilities;
    if (offered.isEmpty) return;
    if (offered.contains('*')) return;
    if (offered.contains(skill)) return;
    throw StateError(
      'mesh: this mesh does not offer the skill "$skill"; it offers [${offered.join(', ')}]',
    );
  }

  /// Answers one request: exactly one reply — a result or an error.
  Future<void> _dispatch(Agent agent, Envelope env) async {
    final raw = env.payload;
    final payload = raw is Map ? raw : <String, dynamic>{};
    final requestId = payload['requestId'] as String? ?? '';
    final params = payload['params'];
    final request = Request(
      peer: agent.peer(),
      skill: payload['skillId'] as String? ?? '',
      params: params is Map
          ? Map<String, dynamic>.from(params)
          : <String, dynamic>{},
      requestId: requestId,
      sessionId: agent.sessionId(),
      deadline: payload['deadline'] as String? ?? '',
    );

    Map<String, dynamic> response;
    try {
      await _admit(env, request.peer, request.skill);
      final handler = _handler;
      if (handler == null) throw StateError('mesh: no handler is registered');
      final result = await handler(request);
      response = {
        'requestId': requestId,
        'result': result,
        'error': '',
        'completedAt': newRfc3339(),
      };
    } catch (e) {
      response = {
        'requestId': requestId,
        'result': <String, dynamic>{},
        'error': _errorMessage(e),
        'completedAt': newRfc3339(),
      };
    }

    try {
      await _send(
        agent,
        newEnvelope(
          type: typeSkillResponse,
          from: peerId,
          to: request.peer,
          sessionId: agent.sessionId(),
          payload: response,
        ),
      );
    } catch (_) {
      // The peer is gone; nothing else to do.
    }
  }

  /// Sends on a session, one message at a time.
  Future<void> _send(Agent agent, Envelope env) {
    final queue = _sendQueues.putIfAbsent(agent, () => _SendQueue());
    return queue.send(() => agent.send(env));
  }
}

/// Builds a mesh and starts it serving.
Future<Mesh> mesh([MeshOptions? options]) async {
  final m = Mesh(options ?? MeshOptions());
  await m.serve();
  return m;
}

/// Splits a "host:port" address into its two parts.
({String host, int port}) _splitAddress(String address) {
  final trimmed = address.trim();
  final at = trimmed.lastIndexOf(':');
  if (at < 0) {
    throw FormatException('mesh: "$address" is not a host:port address');
  }
  final host = trimmed
      .substring(0, at)
      .replaceAll(RegExp(r'^\['), '')
      .replaceAll(RegExp(r'\]$'), '');
  final port = int.tryParse(trimmed.substring(at + 1));
  if (port == null || port < 0 || port > 65535) {
    throw FormatException('mesh: "$address" has no port');
  }
  return (host: host, port: port);
}

/// The message of an error, whatever was thrown.
String _errorMessage(Object? err) {
  if (err is Error || err is Exception) return err.toString();
  if (err is String) return err;
  return err.toString();
}
