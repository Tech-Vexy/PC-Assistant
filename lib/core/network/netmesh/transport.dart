// NetMesh — transport streams (Dart port of ts/src/transport.ts,
// ts/src/stream.ts and ts/src/listener.ts).
//
// A NetStream is a framed-envelope channel: read(n) returns up to n
// bytes or null on EOF, write sends bytes, close ends it. The peer
// ids are transport-level hints only — the handshake's signed card
// is the fact.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'envelope.dart';

/// Metadata about a stream.
class StreamMetadata {
  StreamMetadata({required this.transportName, this.rttMs});

  final String transportName;
  final int? rttMs;
}

/// A bidirectional byte stream between two peers.
abstract class NetStream implements ByteChannel {
  /// Reads up to [n] bytes; null on EOF. May return fewer.
  @override
  Future<Uint8List?> read(int n);

  @override
  Future<void> write(Uint8List b);

  @override
  Future<void> close();

  /// The remote peer's transport-level id (a hint, not identity).
  String remotePeerId();

  /// The local peer's transport-level id.
  String localPeerId();

  StreamMetadata metadata();
}

/// Thrown when a peer cannot be reached.
class ErrUnreachable implements Exception {
  ErrUnreachable(this.peer);
  final String peer;
  @override
  String toString() => 'unreachable: $peer';
}

/// Thrown when the transport is closed.
class ErrClosed implements Exception {
  @override
  String toString() => 'closed';
}

/// A dart:io Socket as a NetStream.
///
/// The socket is buffered: a subscription feeds an internal queue so
/// read(n) never loses data between calls.
class SocketStream extends NetStream {
  SocketStream._(this._socket, this._local, this._remote, this._metadata);

  final Socket _socket;
  final String _local;
  final String _remote;
  final StreamMetadata _metadata;

  final List<Uint8List> _buf = [];
  int _bufLen = 0;
  final List<Completer<void>> _waiters = [];
  bool _eof = false;
  bool _closed = false;
  late final StreamSubscription<List<int>> _sub;

  /// Wraps an already-connected socket.
  factory SocketStream.connected(
    Socket socket, {
    required String localPeerId,
    required String remotePeerId,
    String transportName = 'tcp',
  }) {
    final s = SocketStream._(
      socket,
      localPeerId,
      remotePeerId,
      StreamMetadata(transportName: transportName),
    );
    s._sub = socket.listen(
      s._onData,
      onError: (_) => s._onEof(),
      onDone: s._onEof,
      cancelOnError: false,
    );
    return s;
  }

  void _onData(List<int> data) {
    if (data.isEmpty) return;
    _buf.add(Uint8List.fromList(data));
    _bufLen += data.length;
    _wake();
  }

  void _onEof() {
    _eof = true;
    _wake();
  }

  void _wake() {
    while (_waiters.isNotEmpty &&
        (_bufLen > 0 || _eof || _closed)) {
      _waiters.removeAt(0).complete();
    }
  }

  @override
  Future<Uint8List?> read(int n) async {
    while (_bufLen == 0 && !_eof && !_closed) {
      final c = Completer<void>();
      _waiters.add(c);
      await c.future;
    }
    if (_bufLen == 0) return null; // EOF or closed
    final out = Uint8List(n < _bufLen ? n : _bufLen);
    var off = 0;
    while (off < out.length && _buf.isNotEmpty) {
      final head = _buf.first;
      final take = head.length > out.length - off ? out.length - off : head.length;
      out.setRange(off, off + take, head.sublist(0, take));
      off += take;
      _bufLen -= take;
      if (take == head.length) {
        _buf.removeAt(0);
      } else {
        _buf[0] = Uint8List.fromList(head.sublist(take));
      }
    }
    return out;
  }

  @override
  Future<void> write(Uint8List b) async {
    if (_closed) throw ErrClosed();
    _socket.add(b);
    await _socket.flush();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _eof = true;
    _wake();
    await _sub.cancel();
    _socket.destroy();
  }

  @override
  String remotePeerId() => _remote;

  @override
  String localPeerId() => _local;

  @override
  StreamMetadata metadata() => _metadata;
}

/// Dials a TCP host:port and returns a NetStream.
Future<NetStream> dialTcp(
  String host,
  int port, {
  required String localPeerId,
  required String remotePeerId,
  Duration? timeout,
}) async {
  final socket = await Socket.connect(host, port, timeout: timeout);
  return SocketStream.connected(
    socket,
    localPeerId: localPeerId,
    remotePeerId: remotePeerId,
  );
}

/// A TCP listener that accepts connections and hands each a
/// NetStream to [onConnect].
class TcpListener {
  TcpListener._(this._server, this._localPeerId, this._onConnect);

  final ServerSocket _server;
  final String _localPeerId;
  final void Function(NetStream) _onConnect;

  /// Binds a TCP listener. [port] 0 lets the OS pick.
  static Future<TcpListener> bind({
    required String host,
    required int port,
    required String localPeerId,
    required void Function(NetStream) onConnect,
  }) async {
    final server = await ServerSocket.bind(host, port);
    final listener = TcpListener._(server, localPeerId, onConnect);
    server.listen((socket) {
      // The remote peer's transport-level id is unknown until the
      // handshake; the signed card is the real identity.
      final stream = SocketStream.connected(
        socket,
        localPeerId: localPeerId,
        remotePeerId: '',
      );
      onConnect(stream);
    });
    return listener;
  }

  /// The port actually bound.
  int get boundPort => _server.port;

  /// The address actually bound, as "host:port".
  String get address => '${_server.address.address}:${_server.port}';

  Future<void> close() => _server.close();
}
