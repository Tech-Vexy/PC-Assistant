import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Dart client for the Kotlin NetMesh runtime on Android.
///
/// The runtime (`NetMeshRuntime.kt` + the vendored `netmesh/` SDK,
/// NetMesh v1.31.0) is owned by `AssistantForegroundService`, so the
/// mesh survives the Flutter UI lifecycle. This class is the typed
/// surface Dart uses:
///
/// - [start]/[stop]/[status]/[peerId] — lifecycle
/// - [addPeer]/[callSkill]/[peers] — outbound calls (peer must be
///   added with its "host:port" address first; the runtime dials and
///   pools the session)
/// - [events] — `started`, `stopped`, `peer_found`
/// - [setSkillHandler] — inbound SKILL_REQUESTs are forwarded here;
///   return a JSON-encodable map for the result or throw for an
///   error reply. Route to `ToolDispatcher` for remote execution.
///
/// All methods are no-ops that throw [UnsupportedError] on non-Android
/// builds — use `NetMeshNetworkAdapter` (pure Dart port) elsewhere.
class NetMeshKotlinBridge {
  NetMeshKotlinBridge._();

  static const MethodChannel _channel =
      MethodChannel('com.veldrine.zen_ai/netmesh');
  static const MethodChannel _dartChannel =
      MethodChannel('com.veldrine.zen_ai/netmesh_dart');
  static const EventChannel _events =
      EventChannel('com.veldrine.zen_ai/netmesh_events');

  static bool get isSupported => Platform.isAndroid;

  static final StreamController<Map<String, dynamic>> _eventController =
      StreamController<Map<String, dynamic>>.broadcast();
  static StreamSubscription<dynamic>? _eventSub;

  /// Inbound skill handler: (request) -> result map. Set once at app
  /// start; requests arriving with no handler get an error reply.
  static FutureOr<Map<String, dynamic>> Function(
    Map<String, dynamic> request,
  )? skillHandler;

  /// Registers the Dart-side handler for inbound skill requests and
  /// the event stream. Idempotent; call once at startup.
  static void init() {
    if (!isSupported) return;
    _dartChannel.setMethodCallHandler(_onDartCall);
    _eventSub ??= _events.receiveBroadcastStream().listen((event) {
      if (event is Map) {
        _eventController.add(Map<String, dynamic>.from(event));
      }
    });
  }

  static Future<dynamic> _onDartCall(MethodCall call) async {
    if (call.method != 'handleSkillRequest') {
      throw MissingPluginException('unknown netmesh_dart method ${call.method}');
    }
    final args = Map<String, dynamic>.from(call.arguments as Map);
    final handler = skillHandler;
    if (handler == null) {
      return {'error': 'netmesh: no skill handler registered'};
    }
    try {
      final result = await handler(args);
      return {'result': jsonEncode(result)};
    } catch (e) {
      return {'error': e.toString()};
    }
  }

  /// Mesh events: `started`, `stopped`, `peer_found`.
  static Stream<Map<String, dynamic>> get events => _eventController.stream;

  /// Starts the mesh. [capabilities] are the skill ids this device
  /// advertises on its signed card — the admission ceiling for
  /// inbound calls. [advertise] enables the DNS-SD responder
  /// (disabled by default: Android Doze drops multicast).
  static Future<Map<String, dynamic>> start({
    String displayName = 'device-assistant',
    List<String> capabilities = const [],
    int port = 0,
    bool advertise = false,
    String expectedPeer = '',
  }) async {
    _requireAndroid();
    final result = await _channel.invokeMethod<Map<dynamic, dynamic>>('start', {
      'displayName': displayName,
      'capabilities': capabilities,
      'port': port,
      'advertise': advertise,
      'expectedPeer': expectedPeer,
    });
    return result == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(result);
  }

  static Future<void> stop() async {
    _requireAndroid();
    await _channel.invokeMethod('stop');
  }

  static Future<Map<String, dynamic>> status() async {
    _requireAndroid();
    final result = await _channel.invokeMethod<Map<dynamic, dynamic>>('status');
    return result == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(result);
  }

  static Future<String> peerId() async {
    _requireAndroid();
    return await _channel.invokeMethod<String>('peerId') ?? '';
  }

  /// Remembers a peer's "host:port" address so [callSkill] can dial
  /// it. The runtime performs the secure handshake on first use.
  static Future<void> addPeer(String peerId, String address) async {
    _requireAndroid();
    await _channel.invokeMethod('addPeer', {
      'peerId': peerId,
      'address': address,
    });
  }

  /// Calls a skill on a peer; returns the result map. The peer must
  /// have been added via [addPeer] (or discovered via `peer_found`).
  static Future<Map<String, dynamic>> callSkill(
    String peerId,
    String skill, {
    Map<String, dynamic> params = const {},
  }) async {
    _requireAndroid();
    final raw = await _channel.invokeMethod<String>('callSkill', {
      'peerId': peerId,
      'skill': skill,
      'params': jsonEncode(params),
    });
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic>
        ? decoded
        : <String, dynamic>{};
  }

  /// The peers the runtime currently knows (peerId/address/card info).
  static Future<List<Map<String, dynamic>>> peers() async {
    _requireAndroid();
    final status = await status();
    final list = status['peers'];
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList(growable: false);
  }

  static void _requireAndroid() {
    if (!isSupported) {
      throw UnsupportedError(
        'NetMeshKotlinBridge is only available on Android; '
        'use NetMeshNetworkAdapter (Dart SDK) on other platforms.',
      );
    }
  }
}
