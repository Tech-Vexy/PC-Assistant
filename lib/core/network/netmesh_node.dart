import 'dart:async';
import 'dart:typed_data';

import '../security/agent_policy_engine.dart';
import '../security/key_vault.dart';
import 'netmesh/dnssd.dart';
import 'netmesh/identity.dart';
import 'netmesh/mesh.dart';
import 'netmesh/admission.dart';
import 'netmesh_adapter.dart';

/// A serving NetMesh node: this device joins the mesh, advertises
/// itself over DNS-SD, answers inbound SKILL_REQUESTs through [executor]
/// (wired to `ToolDispatcher.dispatch`), and exposes outbound calls via
/// [adapter] (`NetworkAdapter`).
///
/// ```dart
/// final node = NetMeshNode(
///   keyVault: keyVault,
///   executor: (tool, args) => dispatcher.dispatch(toolName: tool, args: args),
///   displayName: 'desktop-assistant',
/// );
/// await node.start();
/// ```
///
/// The Ed25519 identity is persisted in [KeyVault] so the peer id is
/// stable across restarts. Runs on any platform with `dart:io`
/// sockets — desktop and Android alike (on Android the Kotlin SDK in
/// the foreground service is the lifecycle-correct path instead).
class NetMeshNode {
  /// Skills denied to remote NetMesh peers. Backed by
  /// [AgentPolicyEngine.dangerousRemoteTools] as the single source of truth.
  static const Set<String> dangerousSkills =
      AgentPolicyEngine.dangerousRemoteTools;

  NetMeshNode({
    required KeyVault keyVault,
    required Future<Map<String, dynamic>> Function(
      String skill,
      Map<String, dynamic> args,
    ) executor,
    String displayName = 'device-assistant',
    List<String>? capabilities,
    List<String>? protocols,
    FutureOr<void> Function(String peerId, String skill)? authorize,
  })  : _keyVault = keyVault,
        _executor = executor,
        _displayName = displayName,
        _capabilities = capabilities,
        _protocols = protocols,
        _authorize = authorize;

  final KeyVault _keyVault;
  final Future<Map<String, dynamic>> Function(
    String skill,
    Map<String, dynamic> args,
  ) _executor;
  final String _displayName;
  final List<String>? _capabilities;
  final List<String>? _protocols;
  final FutureOr<void> Function(String peerId, String skill)? _authorize;

  Mesh? _mesh;
  NetMeshNetworkAdapter? _adapter;
  String? _dialableAddress;
  bool _closed = false;

  /// This node's peer id (64-hex Ed25519 public key) once started.
  String get peerId => _mesh?.peerId ?? '';

  /// The port the listener bound.
  int get port => _mesh?.port() ?? 0;

  /// The "host:port" address peers dial — a routable address, not the
  /// `0.0.0.0` wildcard the listener binds.
  String get address => _dialableAddress ?? _mesh?.address() ?? '';

  /// Whether the node is serving.
  bool get isRunning => _mesh != null && !_closed;

  /// The [NetworkAdapter] view for outbound calls and discovery.
  NetMeshNetworkAdapter get adapter {
    final a = _adapter;
    if (a == null) {
      throw StateError('NetMeshNode: call start() first');
    }
    return a;
  }

  /// Starts the mesh: listener + DNS-SD responder + dispatcher.
  Future<NetMeshNode> start({
    String host = '0.0.0.0',
    int port = 0,
    bool advertise = true,
    String? expectedPeer,
    int? mdnsPort,
  }) async {
    if (_mesh != null) return this;
    if (_closed) throw StateError('NetMeshNode: the node is closed');

    final seedHex = await _keyVault.getOrCreateNetMeshSeed();
    final kp = await KeyPair.fromBytes(
      Uint8List.fromList(_hexToBytes(seedHex)),
    );
    final gate = CapabilityGate()
      ..enable()
      ..requireCapability(typeSkillRequest);
    FutureOr<void> authorize(String peerId, String skill) async {
      if (dangerousSkills.contains(skill)) {
        throw StateError(
          'NetMesh denied dangerous skill "$skill" for peer $peerId',
        );
      }
      final custom = _authorize;
      if (custom != null) {
        await custom(peerId, skill);
      }
    }

    final mesh = Mesh(MeshOptions(
      name: _displayName,
      capabilities: _capabilities ?? const <String>['*'],
      protocols: _protocols,
      key: kp,
      host: host,
      port: port,
      advertise: advertise,
      mdnsPort: mdnsPort,
      expectedPeer: expectedPeer,
      gate: gate,
      authorize: authorize,
      handler: _handleRequest,
    ));
    await mesh.start();

    _mesh = mesh;
    _dialableAddress = host == '0.0.0.0' || host == '::' || host == '*'
        ? '${await primaryAddress()}:${mesh.port()}'
        : mesh.address();
    _adapter = NetMeshNetworkAdapter(mesh);
    return this;
  }

  /// Files a peer under a "host:port" address so outbound calls can
  /// dial it (DNS-SD discovery normally does this automatically).
  void addPeer(String peerId, String address) {
    _mesh?.addPeer(peerId, address);
  }

  /// The peers the mesh currently knows (peerId → address).
  List<String> get peers => _mesh?.peers() ?? const <String>[];

  /// The address a peer is filed under, if known.
  String? peerAddress(String peerId) => _mesh?.peerAddress(peerId);

  /// Stops the mesh and closes the adapter.
  Future<void> stop() async {
    _closed = true;
    _dialableAddress = null;
    final a = _adapter;
    _adapter = null;
    if (a != null) await a.dispose();
    final m = _mesh;
    _mesh = null;
    if (m != null) await m.close();
  }

  /// Answers one inbound skill request by routing it to the executor.
  /// Errors become the reply's `error` field — the mesh's
  /// exactly-one-reply rule is preserved either way.
  Future<Map<String, dynamic>> _handleRequest(Request request) async {
    try {
      return await _executor(request.skill, request.params);
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  static List<int> _hexToBytes(String hex) {
    final out = List<int>.filled(hex.length ~/ 2, 0);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}
