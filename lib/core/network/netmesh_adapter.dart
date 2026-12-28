import 'dart:async';

import 'netmesh/mesh.dart';
import 'network_adapter.dart';
import 'pc_remote_session.dart';

/// [NetworkAdapter] implementation backed by the NetMesh SDK port
/// (`lib/core/network/netmesh/`).
///
/// Wire mapping: a [RemoteCommand] becomes a NetMesh `SKILL_REQUEST`
/// whose `skillId` is the tool name and whose `params` are the tool
/// arguments; the handler's `result` becomes the [OperationResult]
/// data. The remote peer must be a NetMesh agent whose handler routes
/// skill ids to its own capability layer.
///
/// ```dart
/// final mesh = await netmeshMesh(
///   MeshOptions(name: 'device-assistant', handler: mySkillHandler),
/// );
/// final adapter = NetMeshNetworkAdapter(mesh);
/// ```
class NetMeshNetworkAdapter implements NetworkAdapter {
  NetMeshNetworkAdapter(this._mesh);

  final Mesh _mesh;
  final StreamController<NetworkEvent> _eventController =
      StreamController<NetworkEvent>.broadcast();
  final Map<String, _NetMeshRemoteSession> _sessions = {};

  @override
  Future<List<RemoteDevice>> discoverDevices() async {
    final devices = <RemoteDevice>[];
    for (final peerId in _mesh.peers()) {
      final address = _mesh.peerAddress(peerId);
      if (address == null) continue;
      final parts = _splitHostPort(address);
      devices.add(RemoteDevice(
        id: peerId,
        name: peerId,
        host: parts.$1,
        port: parts.$2,
        url: address,
      ));
    }
    _eventController.add(const NetworkEvent(type: 'discovery_complete'));
    return devices;
  }

  static (String, int) _splitHostPort(String address) {
    final at = address.lastIndexOf(':');
    if (at < 0) return (address, 0);
    final host = address.substring(0, at)
        .replaceAll(RegExp(r'^\['), '')
        .replaceAll(RegExp(r'\]$'), '');
    return (host, int.tryParse(address.substring(at + 1)) ?? 0);
  }

  @override
  Future<RemoteSession> connect(
    String deviceId, {
    String? authToken,
  }) async {
    // The mesh learns peer addresses from DNS-SD; verify reachability
    // with a zero-cost call only when the caller asks for a session.
    final session = _NetMeshRemoteSession(_mesh, deviceId, _emit);
    _sessions[deviceId] = session;
    return session;
  }

  @override
  Future<OperationResult> executeRemote(
    String deviceId,
    RemoteCommand command, {
    String? authToken,
  }) async {
    try {
      final result = await _mesh.call(
        deviceId,
        command.tool,
        command.args,
      );
      return OperationResult(success: true, data: result);
    } catch (e) {
      return OperationResult(
        success: false,
        data: {'error': e.toString()},
      );
    }
  }

  void _emit(String type, Map<String, dynamic> data, String deviceId) {
    _eventController.add(NetworkEvent(type: type, deviceId: deviceId, data: data));
  }

  @override
  Stream<NetworkEvent> get events => _eventController.stream;

  @override
  Future<void> disconnect(String deviceId) async {
    await _sessions.remove(deviceId)?.close();
  }

  /// Closes the mesh and the event stream.
  Future<void> dispose() async {
    for (final session in _sessions.values) {
      await session.close();
    }
    _sessions.clear();
    await _mesh.close();
    await _eventController.close();
  }
}

class _NetMeshRemoteSession implements RemoteSession {
  _NetMeshRemoteSession(this._mesh, this._peerId, this._onEvent);

  final Mesh _mesh;
  final String _peerId;
  final void Function(String type, Map<String, dynamic> data, String deviceId)
      _onEvent;
  final StreamController<Map<String, dynamic>> _messages =
      StreamController<Map<String, dynamic>>.broadcast();

  @override
  Future<OperationResult> execute(RemoteCommand command) async {
    try {
      final result = await _mesh.call(_peerId, command.tool, command.args);
      final message = <String, dynamic>{
        'type': 'tool_result',
        'tool': command.tool,
        'result': result,
      };
      _messages.add(message);
      _onEvent('tool_result', message, _peerId);
      return OperationResult(success: true, data: result);
    } catch (e) {
      final message = <String, dynamic>{
        'type': 'tool_error',
        'tool': command.tool,
        'error': e.toString(),
      };
      _messages.add(message);
      _onEvent('tool_error', message, _peerId);
      return OperationResult(success: false, data: {'error': e.toString()});
    }
  }

  @override
  Stream<PcScreenFrame> get screenFrames => const Stream.empty();

  @override
  void sendInput(String action, {Map<String, dynamic> args = const {}}) {
    unawaited(_mesh.call(_peerId, 'device.input', {
      'action': action,
      ...args,
    }).catchError((_) => <String, dynamic>{}));
  }

  @override
  Stream<Map<String, dynamic>> get messages => _messages.stream;

  @override
  Future<void> close() async {
    await _messages.close();
  }
}
