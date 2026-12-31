// NetMesh — the DNS-SD responder (Dart port of the Responder class in
// ts/src/mdns.ts).
//
// Advertises this agent over multicast DNS, the RFC 6762 way: probe
// for the name before using it, announce twice a second apart,
// answer and defend owned names, lose the lexicographic tiebreak and
// rename on a real conflict, cache-flush unique records, and say
// goodbye on shutdown.
//
// The socket is dart:io's RawDatagramSocket on UDP/5353 joined to
// 224.0.0.251. dart:io does not expose the multicast TTL, so the
// default is used — fine on a link-local segment, which is where
// mDNS lives anyway.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'dnssd.dart';

/// The states a responder moves through.
const String stateProbing = 'probing';
const String stateAnnouncing = 'announcing';
const String stateEstablished = 'established';
const String stateClosed = 'closed';

/// The options a responder is built with.
class ResponderOptions {
  ResponderOptions({
    required this.peerId,
    required this.port,
    this.address,
    this.capabilities = const [],
    this.protocols = const [],
    this.host = '0.0.0.0',
    this.mdnsPort = multicastPort,
    this.multicast = true,
    this.probeDelay,
    this.probeInterval = 250,
    this.probeCount = 3,
    this.announceInterval = 1000,
    this.deferDelay = 1000,
    this.onPeer,
  });

  /// This agent's identity.
  final String peerId;

  /// The port this agent's transport listens on.
  final int port;

  /// The address to publish. Empty means "detect".
  final String? address;

  /// What this agent says it can do.
  final List<String> capabilities;

  /// What this agent says it speaks.
  final List<String> protocols;

  /// The host to listen on.
  final String host;

  /// The port to listen on. Zero means any free port.
  final int mdnsPort;

  /// Whether to join the mDNS group.
  final bool multicast;

  /// How long to wait before the first probe. Null = random 0-250 ms.
  final int? probeDelay;

  /// The gap between two probes.
  final int probeInterval;

  /// How many probes to send.
  final int probeCount;

  /// The gap between the two announcements.
  final int announceInterval;

  /// How long to wait before probing again after losing the tiebreak.
  final int deferDelay;

  /// Called when the responder hears a DNS-SD response for a service
  /// that is not its own: (peerId, "host:port").
  final void Function(String peerId, String address)? onPeer;
}

/// Advertises this agent over multicast DNS.
class Responder {
  Responder(ResponderOptions options)
    : opts = options,
      publishedAddress = options.address ?? '',
      base = defaultService(
        options.peerId,
        options.port,
        options.address ?? '',
        options.capabilities,
        options.protocols,
      ),
      service = defaultService(
        options.peerId,
        options.port,
        options.address ?? '',
        options.capabilities,
        options.protocols,
      );

  final ResponderOptions opts;
  final DnsService base;
  String publishedAddress;
  DnsService service;

  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  bool _closed = false;
  String _state = stateProbing;
  String _outcome = 'none'; // "none" | "conflict"
  bool _deferred = false;
  int _delay = 0;
  int _probes = 0;
  int _announcements = 0;
  int _answers = 0;
  int _defenses = 0;
  int _conflicts = 0;
  int _renames = 0;
  Timer? _timer;
  Completer<void>? _wakeSignal;
  bool _progressStarted = false;

  /// The address this responder publishes. Resolved during
  /// [start]; "" before then.
  String get address => publishedAddress;

  /// The port the responder is actually bound to.
  int get boundPort => _socket?.port ?? opts.mdnsPort;

  /// Where the responder is in the startup sequence.
  String getState() => _state;

  /// The instance name the responder is using now (may have changed
  /// after a conflict).
  String instanceName() => service.instance;

  int probeCount() => _probes;
  int announcementCount() => _announcements;
  int answerCount() => _answers;
  int defenseCount() => _defenses;
  int conflictCount() => _conflicts;
  int renameCount() => _renames;

  /// Starts answering and begins the probe/announce sequence.
  Future<Responder> start() async {
    if (_socket != null) return this;
    // Only a socket on the mDNS group needs to share its port.
    final socket = await RawDatagramSocket.bind(
      opts.host == '0.0.0.0'
          ? InternetAddress.anyIPv4
          : InternetAddress(opts.host),
      opts.mdnsPort,
      reuseAddress: opts.multicast,
    );
    if (opts.multicast) {
      try {
        socket.joinMulticast(InternetAddress(multicastGroup));
      } catch (_) {
        // A host that cannot multicast still answers queries sent
        // straight to it.
      }
    }
    _socket = socket;
    if (publishedAddress.isEmpty) {
      publishedAddress = await primaryAddress();
    }
    if (service.address.isEmpty) service.address = publishedAddress;
    _sub = socket.listen((event) {
      if (event == RawSocketEvent.read) {
        final dg = socket.receive();
        if (dg == null) return;
        try {
          _handle(Uint8List.fromList(dg.data), dg.address.address, dg.port);
        } catch (_) {
          // A malformed query is not fatal.
        }
      } else if (event == RawSocketEvent.closed) {
        // Keep whatever the socket can still do.
      }
    });
    _startProgress();
    return this;
  }

  /// Stops answering, saying goodbye on the way out.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _state = stateClosed;
    _timer?.cancel();
    _timer = null;
    _wake();
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      // Say goodbye first, while the socket is still open.
      try {
        final packet = goodbyeBytes(service);
        socket.send(packet, InternetAddress(multicastGroup), multicastPort);
        // Give the send a moment to leave before closing.
        await Future<void>.delayed(const Duration(milliseconds: 50));
      } catch (_) {
        // Already gone.
      }
    }
    await _sub?.cancel();
    _sub = null;
    try {
      socket?.close();
    } catch (_) {
      // Already closed.
    }
  }

  // ----- the startup sequence ----------------------------------------------

  void _startProgress() {
    if (_progressStarted) return;
    _progressStarted = true;
    unawaited(_progressLoop());
  }

  Future<void> _progressLoop() async {
    while (!_closed) {
      if (_state == stateProbing) {
        final outcome = await _runProbePhase();
        if (_closed) return;
        if (outcome == 'conflict') {
          _rename();
          continue;
        }
        _state = stateAnnouncing;
        continue;
      }
      if (_state == stateAnnouncing) {
        _announce();
        await _sleep(opts.announceInterval);
        if (_closed) return;
        _announce();
        _state = stateEstablished;
        continue;
      }
      if (_state == stateEstablished) {
        await _waitForWake(100);
        continue;
      }
      return;
    }
  }

  /// Waits for a wake or a timeout.
  Future<void> _waitForWake(int ms) {
    final c = Completer<void>();
    _wakeSignal = c;
    _timer = Timer(Duration(milliseconds: ms), () {
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }

  void _wake() {
    final c = _wakeSignal;
    _wakeSignal = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  Future<void> _sleep(int ms) {
    final c = Completer<void>();
    _timer = Timer(Duration(milliseconds: ms), () {
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }

  /// Probes for the names this responder wants.
  Future<String> _runProbePhase() async {
    while (true) {
      final outcome = await _probeCycle();
      if (_closed) return 'none';
      if (outcome == 'conflict') return 'conflict';
      if (_deferred) {
        // Somebody else's records are lexicographically later:
        // wait a second and probe again (RFC 6762 §8.2).
        _deferred = false;
        _delay = opts.deferDelay;
        continue;
      }
      return 'none';
    }
  }

  Future<String> _probeCycle() async {
    _outcome = 'none';
    var delay = _delay;
    _delay = 0;
    if (delay <= 0) {
      delay = opts.probeDelay ?? Random.secure().nextInt(251);
    }
    if (delay > 0) await _sleep(delay);
    if (_closed) return 'none';
    final start = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < opts.probeCount; i++) {
      final wait =
          start +
          i * opts.probeInterval -
          DateTime.now().millisecondsSinceEpoch;
      if (wait > 0) await _sleep(wait);
      if (_closed) return 'none';
      _sendProbes();
    }
    final rest =
        start +
        opts.probeCount * opts.probeInterval -
        DateTime.now().millisecondsSinceEpoch;
    if (rest > 0) await _sleep(rest);
    return _outcome;
  }

  /// One probe query for each name this responder wants to own.
  void _sendProbes() {
    final service = _currentService();
    final instance = serviceInstanceFullName(service);
    final instanceRecords = uniqueRecords(service, instance);
    if (instanceRecords.isNotEmpty) {
      _send(
        probeBytes(instance, instanceRecords),
        multicastPort,
        multicastGroup,
      );
    }
    final hostRecords = uniqueRecords(service, service.host);
    if (hostRecords.isNotEmpty) {
      _send(
        probeBytes(service.host, hostRecords),
        multicastPort,
        multicastGroup,
      );
    }
    _probes += 2;
  }

  /// The unsolicited announcement of §8.3.
  void _announce() {
    _send(announcementBytes(_currentService()), multicastPort, multicastGroup);
    _announcements += 1;
  }

  /// Takes a new instance name (RFC 6762 §9).
  void _rename() {
    _renames += 1;
    service = renamed(base, _renames + 1);
  }

  // ----- the receive loop ----------------------------------------------------

  /// Deals with one packet.
  void _handle(Uint8List msg, String fromAddress, int fromPort) {
    final parsed = parseMessage(msg);
    if (isResponse(parsed)) {
      _handleResponse(parsed);
      return;
    }
    _handleQuery(msg, parsed, fromAddress, fromPort);
  }

  /// Answers a question, or defends a name.
  void _handleQuery(
    Uint8List raw,
    DnsMessage parsed,
    String fromAddress,
    int fromPort,
  ) {
    if (isProbe(parsed)) {
      _handleProbe(parsed, fromAddress, fromPort);
      return;
    }
    // While probing, the name is not ours yet — do not answer.
    if (_state == stateProbing) return;
    final answer = answerBytes(raw, _currentService());
    if (answer.isEmpty) return;

    // RFC 6762 §10.2: no cache-flush bit in legacy unicast responses.
    final payload = fromPort == multicastPort ? answer : stripFlush(answer);

    _answers += 1;
    final target = _replyTarget(parsed, fromAddress, fromPort);
    _send(payload, target.port, target.address);
  }

  /// Deals with a probe for one of our names (RFC 6762 §8.2).
  void _handleProbe(DnsMessage parsed, String fromAddress, int fromPort) {
    final service = _currentService();
    final theirs = <String, List<DnsRecord>>{};
    for (final record in parsed.authorities) {
      theirs.putIfAbsent(record.name, () => []).add(record);
    }
    for (final entry in theirs.entries) {
      final name = entry.key;
      final proposed = entry.value;
      final ours = uniqueRecords(service, name);
      if (ours.isEmpty) continue;
      if (_state == stateProbing) {
        // Two hosts probing at once: the tiebreak decides.
        if (compareRecords(ours, proposed) < 0) {
          _loseTiebreak();
        }
        continue;
      }
      _defend(name, parsed, fromAddress, fromPort);
    }
  }

  /// Answers a probe for a name this responder owns.
  void _defend(
    String name,
    DnsMessage parsed,
    String fromAddress,
    int fromPort,
  ) {
    final records = uniqueRecords(_currentService(), name);
    if (records.isEmpty) return;
    _defenses += 1;
    final target = _replyTarget(parsed, fromAddress, fromPort);
    var payload = unsolicited(records);
    if (target.port != multicastPort) {
      payload = stripFlush(payload);
    }
    _send(payload, target.port, target.address);
  }

  /// Deals with an answer from somebody else.
  void _handleResponse(DnsMessage parsed) {
    _reportPeer(parsed);
    final service = _currentService();
    var conflicted = false;
    for (final name in [serviceInstanceFullName(service), service.host]) {
      final ours = uniqueRecords(service, name);
      if (ours.isEmpty) continue;
      for (final record in [...parsed.answers, ...parsed.additionals]) {
        if (record.ttl == 0) continue; // a goodbye is not a claim
        for (final mine in ours) {
          if (conflicting(mine, record)) conflicted = true;
        }
      }
    }
    if (!conflicted) return;

    _conflicts += 1;
    if (_state == stateProbing) {
      // Defer to the existing host and choose new names (§8.1).
      _outcome = 'conflict';
    } else {
      // Reset to probing and go through the startup steps (§9).
      _state = stateProbing;
      _wake();
    }
  }

  /// Tells the owner about a peer it heard on the group: peer id
  /// from TXT, port from SRV, address from A.
  void _reportPeer(DnsMessage parsed) {
    final hook = opts.onPeer;
    if (hook == null) return;
    final records = [...parsed.answers, ...parsed.additionals];
    for (final txt in records) {
      if (txt.rtype != typeTxt) continue;
      if (!txt.name.endsWith(fullServiceType)) continue;
      final parsedTxt = parseTxt(decodeTxt(txt.rdata), 'peerId');
      if (!parsedTxt.$2 || parsedTxt.$1.isEmpty) continue;
      final peerId = parsedTxt.$1;
      // Our own announcement must not make us a peer of ourselves.
      if (peerId == opts.peerId) return;
      DnsRecord? srv;
      for (final r in records) {
        if (r.rtype == typeSrv && r.name == txt.name) {
          srv = r;
          break;
        }
      }
      if (srv == null || srv.rdata.length < 7) continue;
      final port = (srv.rdata[4] << 8) | srv.rdata[5];
      String host;
      try {
        host = decodeName(srv.rdata, 6).name;
      } catch (_) {
        continue;
      }
      DnsRecord? a;
      for (final r in records) {
        if (r.rtype == typeA && r.name == host) {
          a = r;
          break;
        }
      }
      if (a == null || a.rdata.length < 4) continue;
      final address = '${a.rdata[0]}.${a.rdata[1]}.${a.rdata[2]}.${a.rdata[3]}';
      try {
        hook(peerId, '$address:$port');
      } catch (_) {
        // A hook that throws does not take the responder down.
      }
      return;
    }
  }

  /// Gives the name to the host whose records are later.
  void _loseTiebreak() {
    _deferred = true;
    if (_state != stateProbing) {
      _state = stateProbing;
      _wake();
    }
  }

  /// Where an answer goes (RFC 6762 §5.4).
  ({String address, int port}) _replyTarget(
    DnsMessage parsed,
    String fromAddress,
    int fromPort,
  ) {
    if (fromPort != multicastPort) {
      return (address: fromAddress, port: fromPort);
    }
    for (final question in parsed.questions) {
      if (wantsUnicast(question)) {
        return (address: fromAddress, port: fromPort);
      }
    }
    return (address: multicastGroup, port: multicastPort);
  }

  DnsService _currentService() {
    if (service.address.isEmpty) service.address = publishedAddress;
    return service;
  }

  void _send(Uint8List payload, int port, String address) {
    final socket = _socket;
    if (socket == null || _closed) return;
    try {
      socket.send(payload, InternetAddress(address), port);
    } catch (_) {
      // The socket is closed.
    }
  }
}
