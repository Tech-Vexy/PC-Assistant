import 'dart:async';

import 'discovery_service.dart';
import 'pc_bridge_client.dart';
import 'pc_remote_session.dart';

/// A discovered remote device node on the network.
class RemoteDevice {
  final String id;
  final String name;
  final String host;
  final int port;
  final String url;
  final String platform;

  /// Server's advertised TLS certificate fingerprint (SHA-256 of DER), used
  /// to pin self-signed `https://`/`wss://` endpoints.
  final String? tlsFingerprint;

  const RemoteDevice({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    required this.url,
    this.platform = 'unknown',
    this.tlsFingerprint,
  });

  factory RemoteDevice.fromDiscovered(DiscoveredPcServer server) {
    return RemoteDevice(
      id: server.url,
      name: server.hostname,
      host: server.ip,
      port: server.port,
      url: server.url,
      platform: server.platform,
      tlsFingerprint: server.tlsFingerprint,
    );
  }
}

/// A tool/command to execute on a remote device node.
class RemoteCommand {
  final String tool;
  final Map<String, dynamic> args;

  const RemoteCommand({required this.tool, this.args = const {}});
}

/// Result of a remote operation.
class OperationResult {
  final bool success;
  final Map<String, dynamic> data;

  const OperationResult({required this.success, this.data = const {}});
}

/// Network-level event emitted by the adapter (session state, remote tool
/// calls, approval requests, screen frames are surfaced via [RemoteSession]).
class NetworkEvent {
  final String type;
  final String? deviceId;
  final Map<String, dynamic> data;

  const NetworkEvent({
    required this.type,
    this.deviceId,
    this.data = const {},
  });
}

/// An established session with a remote device node.
abstract class RemoteSession {
  /// Executes a tool on the remote host (approval-gated server-side).
  Future<OperationResult> execute(RemoteCommand command);

  /// Live screen frames while subscribed (empty stream if unsupported).
  Stream<PcScreenFrame> get screenFrames;

  /// Injects remote input (click/type/scroll/key/hotkey/drag).
  void sendInput(String action, {Map<String, dynamic> args = const {}});

  /// Raw decoded messages from the remote node.
  Stream<Map<String, dynamic>> get messages;

  Future<void> close();
}

/// Transport-agnostic device networking contract (CDAN `NetworkAdapter`).
///
/// The agent runtime depends only on this interface; concrete transports
/// (today: HTTP+SSE+WS bridge daemon; future: NetMesh/QUIC) implement it
/// behind the scenes.
abstract interface class NetworkAdapter {
  /// Discovers remote device nodes (LAN broadcast, rendezvous, or mesh).
  Future<List<RemoteDevice>> discoverDevices();

  /// Opens a session to [deviceId] (typically the device [RemoteDevice.id]).
  Future<RemoteSession> connect(String deviceId, {String? authToken});

  /// One-shot remote command without holding a session open.
  Future<OperationResult> executeRemote(
    String deviceId,
    RemoteCommand command, {
    String? authToken,
  });

  /// Aggregated network events across active sessions.
  Stream<NetworkEvent> get events;

  Future<void> disconnect(String deviceId);
}

/// [NetworkAdapter] implementation backed by the PC Assistant bridge
/// protocol: UDP discovery + HTTP `/test-tool` + `/ws/session` WebSocket.
///
/// This is the transport shim that a future NetMesh adapter replaces without
/// touching agent code.
class BridgeNetworkAdapter implements NetworkAdapter {
  final DiscoveryService _discovery;
  final Map<String, RemoteDevice> _devices = {};
  final Map<String, _BridgeRemoteSession> _sessions = {};
  final StreamController<NetworkEvent> _eventController =
      StreamController<NetworkEvent>.broadcast();

  BridgeNetworkAdapter({DiscoveryService? discovery})
      : _discovery = discovery ?? DiscoveryService();

  @override
  Future<List<RemoteDevice>> discoverDevices() async {
    final servers = await _discovery.discoverServers();
    for (final server in servers) {
      final device = RemoteDevice.fromDiscovered(server);
      _devices[device.id] = device;
    }
    _eventController.add(const NetworkEvent(type: 'discovery_complete'));
    return _devices.values.toList(growable: false);
  }

  RemoteDevice? _resolveDevice(String deviceId) {
    final direct = _devices[deviceId];
    if (direct != null) return direct;
    if (!_looksLikeUrl(deviceId)) return null;
    final uri = Uri.tryParse(deviceId);
    return RemoteDevice(
      id: deviceId,
      name: uri?.host ?? deviceId,
      host: uri?.host ?? deviceId,
      port: uri != null && uri.hasPort ? uri.port : 3000,
      url: deviceId,
    );
  }

  static bool _looksLikeUrl(String value) => value.contains('://');

  @override
  Future<RemoteSession> connect(
    String deviceId, {
    String? authToken,
  }) async {
    final device = _resolveDevice(deviceId);
    if (device == null) {
      throw StateError('Unknown remote device: $deviceId');
    }
    final session = await _BridgeRemoteSession.open(
      device,
      authToken: authToken,
      onEvent: (type, data) => _eventController.add(
        NetworkEvent(type: type, deviceId: device.id, data: data),
      ),
    );
    _sessions[device.id] = session;
    return session;
  }

  @override
  Future<OperationResult> executeRemote(
    String deviceId,
    RemoteCommand command, {
    String? authToken,
  }) async {
    final device = _resolveDevice(deviceId);
    if (device == null) {
      return const OperationResult(
        success: false,
        data: {'error': 'Unknown remote device'},
      );
    }
    final client = PcBridgeClient(
      serverUrl: device.url,
      authToken: authToken,
      serverCertFingerprint: device.tlsFingerprint,
    );
    final result = await client.delegateTool(
      tool: command.tool,
      args: command.args,
    );
    final status = result['status']?.toString();
    return OperationResult(
      success: status != 'error' && status != 'denied',
      data: result,
    );
  }

  @override
  Stream<NetworkEvent> get events => _eventController.stream;

  @override
  Future<void> disconnect(String deviceId) async {
    final session = _sessions.remove(deviceId);
    await session?.close();
  }

  Future<void> dispose() async {
    for (final session in _sessions.values) {
      await session.close();
    }
    _sessions.clear();
    await _eventController.close();
  }
}

class _BridgeRemoteSession implements RemoteSession {
  final RemoteDevice device;
  final PcRemoteSession _ws;
  final PcBridgeClient _rest;
  final void Function(String type, Map<String, dynamic> data)? onEvent;
  late final Stream<PcScreenFrame> _frames;
  late final Stream<Map<String, dynamic>> _messages;

  _BridgeRemoteSession._({
    required this.device,
    required PcRemoteSession ws,
    required PcBridgeClient rest,
    this.onEvent,
  })  : _ws = ws,
        _rest = rest {
    _frames = _ws.screenFrames;
    _messages = _ws.messages.map((m) {
      final type = m['type']?.toString() ?? 'message';
      onEvent?.call(type, m);
      return m;
    });
  }

  static Future<_BridgeRemoteSession> open(
    RemoteDevice device, {
    String? authToken,
    void Function(String type, Map<String, dynamic> data)? onEvent,
  }) async {
    final ws = await PcRemoteSession.connect(
      device.url,
      authToken: authToken,
      certFingerprint: device.tlsFingerprint,
    );
    final rest = PcBridgeClient(
      serverUrl: device.url,
      authToken: authToken,
      serverCertFingerprint: device.tlsFingerprint,
    );
    return _BridgeRemoteSession._(
      device: device,
      ws: ws,
      rest: rest,
      onEvent: onEvent,
    );
  }

  @override
  Future<OperationResult> execute(RemoteCommand command) async {
    // Prefer the persistent session channel; fall back to REST /test-tool.
    try {
      final result = await _ws.sendCommand(
        command.tool,
        args: command.args,
        timeout: const Duration(seconds: 60),
      );
      final status = result['status']?.toString();
      return OperationResult(
        success: status != 'error' && status != 'denied',
        data: result,
      );
    } catch (_) {
      final result = await _rest.delegateTool(
        tool: command.tool,
        args: command.args,
      );
      final status = result['status']?.toString();
      return OperationResult(
        success: status != 'error' && status != 'denied',
        data: result,
      );
    }
  }

  @override
  Stream<PcScreenFrame> get screenFrames => _frames;

  @override
  void sendInput(String action, {Map<String, dynamic> args = const {}}) {
    _ws.sendInput(action, args: args);
  }

  @override
  Stream<Map<String, dynamic>> get messages => _messages;

  @override
  Future<void> close() async {
    await _ws.dispose();
  }
}
