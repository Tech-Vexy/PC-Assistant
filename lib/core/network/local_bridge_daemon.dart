import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';

import '../database/local_database.dart';
import '../security/agent_policy_engine.dart';
import '../security/key_vault.dart';
import '../security/sensitive_app_guard.dart';
import '../sync/layers/clipboard_sync_layer.dart';
import '../sync/layers/file_sync_layer.dart';
import '../sync/layers/memory_sync_layer.dart';
import '../sync/layers/notification_sync_layer.dart';
import '../sync/sync_layer_host.dart';
import 'tls_certificate_manager.dart';

/// Executes a named tool on the local [ToolDispatcher]. Wired by the host
/// screen once the dispatcher exists; the daemon stays decoupled from the
/// dispatcher type so it can start earlier in app initialization.
typedef BridgeToolExecutor = Future<Map<String, dynamic>> Function(
  String toolName,
  Map<String, dynamic> args,
);

/// Captures the current desktop frame for remote screen streaming.
typedef RemoteScreenFrameProvider = Future<Uint8List?> Function({int? pid});

/// Executes a remote input action (`click`, `type`, `scroll`, `key`, ...)
/// against the local desktop. Returns whether the action succeeded.
typedef RemoteInputHandler = Future<bool> Function(
  String action,
  Map<String, dynamic> args,
);

/// Lists the desktop windows currently visible for remote privacy checks.
typedef RemoteDesktopWindowsProvider =
    Future<List<Map<String, dynamic>>> Function();

/// Embedded PC Assistant bridge daemon for desktop builds (Linux / Windows /
/// macOS).
///
/// Replaces the external Node.js "PC Assistant server": it serves the same
/// HTTP + SSE surface that [PcBridgeClient] and [DiscoveryService] consume
/// (`/health`, `/test-tool`, `/api/approvals`, `/api/events`,
/// `/api/store/*`, `/api/discovery`) plus the UDP LAN discovery responder,
/// entirely in-process. Dangerous remote tool calls are gated behind
/// one-tap approvals that stream to connected companion devices.
class LocalBridgeDaemon {
  static const String serviceName = 'pc-assistant';
  static const String version = '1.0.0';
  static const int discoveryPort = 35500;
  static const String discoveryMagic = 'PC_ASSISTANT_DISCOVERY';

  static final Logger _log = Logger('LocalBridgeDaemon');

  /// Remote tools that always require an explicit approval decision before
  /// execution when invoked through `/test-tool`. Backed by
  /// [AgentPolicyEngine.dangerousRemoteTools] as the single source of truth.
  static const Set<String> dangerousRemoteTools =
      AgentPolicyEngine.dangerousRemoteTools;

  /// Read-only `computer_use` actions that skip the approval gate.
  static const Set<String> _computerUseSafeActions = {
    'screenshot',
    'capture',
    'inspect',
    'list',
    'status',
    'describe',
    'analyze',
    'look',
    'see',
    'what',
    'read',
  };

  final LocalDatabase database;
  final String? hostnameOverride;
  final int preferredPort;
  final Duration approvalTimeout;

  /// Pairing token required on protected endpoints. When null/empty the
  /// daemon is open (legacy/test mode). Clients authenticate via the
  /// `X-Zen-Auth-Token` header (REST, SSE, and the WS handshake); a legacy
  /// `?token=` query parameter is still accepted for older companions.
  final String? authToken;

  /// Wired by the host after [ToolDispatcher] is constructed.
  BridgeToolExecutor? toolExecutor;

  /// Wired by the host to stream live desktop frames to session subscribers.
  RemoteScreenFrameProvider? screenFrameProvider;

  /// Wired by the host to inject remote input (click/type/scroll/key) into
  /// the local desktop session.
  RemoteInputHandler? inputHandler;

  /// Protects remote frame and input operations from sensitive applications.
  final SensitiveAppGuard? guard;

  /// Provides current desktop windows for the sensitive-app privacy check.
  RemoteDesktopWindowsProvider? desktopWindowsProvider;

  /// Optional vault for per-device sync-layer enable preferences.
  final KeyVault? keyVault;

  /// Reads the local clipboard text for the clipboard sync layer.
  /// Wired by the host (Flutter `Clipboard.getData`).
  Future<String?> Function()? clipboardReader;

  /// Writes text to the local clipboard for the clipboard sync layer.
  /// Wired by the host (Flutter `Clipboard.setData`).
  Future<void> Function(String text)? clipboardWriter;

  /// Host-side registry of Phone Link style sync layers served over
  /// `/ws/session` (`sync.<layer>.<op>` messages).
  late final SyncLayerHost syncHost;

  /// Optional user-provided PEM certificate chain for the TLS listener.
  /// Requires [tlsPrivateKeyPath]; when either is set without the other the
  /// pair is ignored.
  final String? tlsCertificatePath;
  final String? tlsPrivateKeyPath;

  /// Directory holding the auto-generated `server.crt`/`server.key` pair.
  /// Defaults to `getApplicationSupportDirectory()/assistant_data/tls`.
  final Directory? tlsDirectory;

  /// Whether to attempt TLS termination (HTTPS/WSS) on the primary
  /// listener. When `false` the daemon serves plaintext HTTP only —
  /// useful for tests and hosts without `openssl`/user certificates.
  final bool enableTls;

  /// Whether to keep a plaintext HTTP listener running alongside TLS for
  /// legacy companions. Disabled by default to avoid exposing pairing tokens
  /// in cleartext over shared LANs.
  final bool allowPlaintextFallback;

  /// Maximum concurrent `/api/events` SSE subscribers.
  final int maxSseClients;

  /// Maximum concurrent `/ws/session` WebSocket connections.
  final int maxSessionSockets;

  /// Maximum sockets subscribed to the live screen stream at once.
  final int maxScreenSubscribers;

  /// Failed-auth attempts tolerated per remote address within
  /// [_authFailureWindow] before protected endpoints answer 429.
  static const int _authMaxFailures = 10;
  static const Duration _authFailureWindow = Duration(minutes: 1);

  HttpServer? _tlsServer;
  HttpServer? _plainServer;
  TlsCertificateMaterial? _tlsMaterial;
  int? _tlsPort;
  int? _plainPort;
  RawDatagramSocket? _discoverySocket;
  final List<HttpResponse> _sseClients = <HttpResponse>[];
  final List<WebSocket> _sessionSockets = <WebSocket>[];
  final Set<WebSocket> _screenSubscribers = <WebSocket>{};
  Timer? _frameTimer;
  bool _frameCaptureInFlight = false;
  int _sessionFps = 2;
  final Map<String, _PendingApproval> _pendingApprovals =
      <String, _PendingApproval>{};
  String? _lanIp;
  DateTime? _startedAt;
  final Map<String, List<DateTime>> _authFailures =
      <String, List<DateTime>>{};

  LocalBridgeDaemon({
    required this.database,
    this.hostnameOverride,
    this.preferredPort = 3000,
    this.approvalTimeout = const Duration(seconds: 120),
    this.authToken,
    this.tlsCertificatePath,
    this.tlsPrivateKeyPath,
    this.tlsDirectory,
    this.guard,
    this.desktopWindowsProvider,
    this.keyVault,
    this.enableTls = true,
    this.allowPlaintextFallback = false,
    this.maxSseClients = 8,
    this.maxSessionSockets = 8,
    this.maxScreenSubscribers = 8,
  }) {
    syncHost = SyncLayerHost(onEvent: _onSyncLayerEvent)
      ..register(MemorySyncHostLayer(database, keyVault: keyVault))
      ..register(NotificationSyncHostLayer(
        database,
        keyVault: keyVault,
        scrubber: guard == null
            ? null
            : ({
                required String packageName,
                required String title,
                required String text,
              }) =>
                guard!.scrubNotification(
                  packageName: packageName,
                  title: title,
                  text: text,
                ),
        onNotification: (n) => _broadcast({
          'type': 'sync_event',
          'layer': 'notifications',
          'op': 'posted',
          'data': {'notification': n},
        }),
      ))
      ..register(ClipboardSyncHostLayer(
        keyVault: keyVault,
        readClipboard: () async => clipboardReader?.call(),
        writeClipboard: (text) async => clipboardWriter?.call(text),
      ))
      ..register(FileSyncHostLayer(
        keyVault: keyVault,
        approvalRequester: (tool, args) => _requestApproval(tool, args),
      ));
  }

  void _onSyncLayerEvent(
    String layer,
    String op,
    Map<String, dynamic> data,
  ) {
    _broadcast({
      'type': 'sync_event',
      'layer': layer,
      'op': op,
      'data': data,
    });
  }

  bool get isRunning => _tlsServer != null || _plainServer != null;

  /// `true` when the primary listener is serving TLS (HTTPS/WSS).
  bool get tlsEnabled => _tlsServer != null;

  /// SHA-256 fingerprint (lowercase hex) of the served certificate's DER
  /// encoding — clients pin to this value. `null` when TLS is off.
  String? get tlsFingerprint => _tlsMaterial?.fingerprintSha256;

  /// Port of the TLS listener, or `null` when TLS is unavailable.
  int? get tlsPort => _tlsPort;

  /// Port of the plaintext HTTP listener (always served for backward
  /// compatibility with companions that predate TLS support).
  int? get plainPort => _plainPort;

  int? get boundPort => tlsEnabled ? _tlsPort : _plainPort;

  /// Loopback URL used by this device's own [PcBridgeClient]. Prefers the
  /// TLS endpoint when available.
  String? get baseUrl {
    final port = boundPort;
    if (port == null) return null;
    return '${tlsEnabled ? 'https' : 'http'}://127.0.0.1:$port';
  }

  /// Plaintext loopback URL (compat endpoint).
  String? get plainBaseUrl =>
      _plainPort == null ? null : 'http://127.0.0.1:$_plainPort';

  /// LAN URL advertised to companion devices over UDP discovery.
  String? get lanUrl {
    final port = boundPort;
    if (port == null || _lanIp == null) return null;
    return '${tlsEnabled ? 'https' : 'http'}://$_lanIp:$port';
  }

  /// Plaintext LAN URL (compat endpoint).
  String? get plainLanUrl =>
      _plainPort == null || _lanIp == null
          ? null
          : 'http://$_lanIp:$_plainPort';

  String get hostname =>
      hostnameOverride ??
      Platform.environment['HOSTNAME'] ??
      Platform.environment['COMPUTERNAME'] ??
      'PC Assistant';

  String get platform => Platform.isWindows
      ? 'windows'
      : Platform.isLinux
          ? 'linux'
          : Platform.isMacOS
              ? 'macos'
              : 'desktop';

  /// Public view of pending remote approvals (matches `/api/approvals`).
  List<Map<String, dynamic>> get pendingApprovals => _pendingApprovals.values
      .map((a) => a.toJson())
      .toList(growable: false);

  /// Starts the HTTP(S) bridge and the UDP discovery responder.
  ///
  /// When a TLS identity is available the primary listener on
  /// [preferredPort] serves HTTPS/WSS; a plaintext HTTP listener is always
  /// bound alongside it on `preferredPort + 1` for backward compatibility
  /// with companions that predate TLS support. Returns the loopback base
  /// URL (TLS preferred), or `null` if no listener could be bound.
  Future<String?> start() async {
    if (isRunning) return baseUrl;
    final lanIps = await _detectLanIps();
    _lanIp = lanIps.first;
    _startedAt = DateTime.now();

    _tlsMaterial = enableTls
        ? await TlsCertificateManager.resolve(
            directory: tlsDirectory ??
                await TlsCertificateManager.defaultDirectory(),
            certificatePath: tlsCertificatePath ??
                Platform.environment['ZEN_TLS_CERT_PATH'],
            privateKeyPath: tlsPrivateKeyPath ??
                Platform.environment['ZEN_TLS_KEY_PATH'],
            ipAddresses: lanIps,
          )
        : null;

    if (_tlsMaterial != null) {
      _tlsServer = await _bind(preferredPort, _tlsMaterial!.context);
      _tlsPort = _tlsServer?.port;
      if (_tlsServer != null) {
        unawaited(_tlsServer!.forEach(_handleRequest));
      }
      if (allowPlaintextFallback) {
        _plainServer = await _bind(preferredPort + 1);
        _plainPort = _plainServer?.port;
      }
    } else {
      if (enableTls) {
        _log.warning(
          'TLS unavailable; starting plaintext bridge listener on '
          'port $preferredPort.',
        );
      }
      _plainServer = await _bind(preferredPort);
      _plainPort = _plainServer?.port;
    }
    if (_plainServer != null) {
      unawaited(_plainServer!.forEach(_handleRequest));
    }
    if (_tlsServer == null && _plainServer == null) {
      _tlsMaterial = null;
      return null;
    }

    unawaited(_startDiscoveryResponder());
    _broadcast({
      'type': 'state',
      'data': {
        'status': 'daemon_started',
        'port': boundPort,
        'tls': tlsEnabled,
      },
    });
    return baseUrl;
  }

  Future<HttpServer?> _bind(int port, [SecurityContext? context]) async {
    try {
      return context != null
          ? await HttpServer.bindSecure(
              InternetAddress.anyIPv4,
              port,
              context,
              shared: true,
            )
          : await HttpServer.bind(
              InternetAddress.anyIPv4,
              port,
              shared: true,
            );
    } catch (_) {
      try {
        return context != null
            ? await HttpServer.bindSecure(
                InternetAddress.anyIPv4,
                0,
                context,
                shared: true,
              )
            : await HttpServer.bind(
                InternetAddress.anyIPv4,
                0,
                shared: true,
              );
      } catch (_) {
        return null;
      }
    }
  }

  Future<void> stop() async {
    _frameTimer?.cancel();
    _frameTimer = null;
    for (final client in _sseClients) {
      try {
        await client.close();
      } catch (_) {}
    }
    _sseClients.clear();
    for (final socket in _sessionSockets) {
      try {
        await socket.close();
      } catch (_) {}
    }
    _sessionSockets.clear();
    _screenSubscribers.clear();
    _authFailures.clear();
    syncHost.reset();
    for (final approval in _pendingApprovals.values) {
      if (!approval.completer.isCompleted) {
        approval.completer.complete(false);
      }
    }
    _pendingApprovals.clear();
    await _tlsServer?.close(force: true);
    _tlsServer = null;
    _tlsPort = null;
    await _plainServer?.close(force: true);
    _plainServer = null;
    _plainPort = null;
    _tlsMaterial = null;
    _discoverySocket?.close();
    _discoverySocket = null;
  }

  // ── HTTP routing ──────────────────────────────────────────────────────────

  /// Endpoints that stay reachable without a pairing token so discovery and
  /// health probes keep working for unpaired devices.
  static const Set<String> publicPaths = {'/health', '/api/discovery'};

  bool _isAuthorized(HttpRequest request) {
    final token = authToken;
    if (token == null || token.isEmpty) return true;
    final headerToken = request.headers.value('x-zen-auth-token');
    if (headerToken != null && _constantTimeEquals(headerToken, token)) {
      return true;
    }
    // Legacy companions may still pass the token as `?token=`; kept for
    // backward compatibility but new clients use the header so tokens
    // never land in URLs or access logs.
    final queryToken = request.uri.queryParameters['token'];
    return queryToken != null && _constantTimeEquals(queryToken, token);
  }

  /// Per-address sliding-window lockout for failed pairing-token attempts.
  /// Only active when [authToken] is configured.
  bool _authRateLimited(HttpRequest request) {
    final token = authToken;
    if (token == null || token.isEmpty) return false;
    final ip = request.connectionInfo?.address.address ?? '';
    if (ip.isEmpty) return false;
    final cutoff = DateTime.now().subtract(_authFailureWindow);
    final failures = _authFailures[ip];
    if (failures == null) return false;
    failures.removeWhere((t) => t.isBefore(cutoff));
    if (failures.isEmpty) {
      _authFailures.remove(ip);
      return false;
    }
    return failures.length >= _authMaxFailures;
  }

  void _recordAuthFailure(HttpRequest request) {
    final token = authToken;
    if (token == null || token.isEmpty) return;
    final ip = request.connectionInfo?.address.address ?? '';
    if (ip.isEmpty) return;
    final failures = _authFailures.putIfAbsent(ip, () => <DateTime>[]);
    final cutoff = DateTime.now().subtract(_authFailureWindow);
    failures.removeWhere((t) => t.isBefore(cutoff));
    failures.add(DateTime.now());
    if (failures.length > _authMaxFailures * 2) {
      failures.removeRange(0, failures.length - _authMaxFailures);
    }
  }

  void _clearAuthFailures(HttpRequest request) {
    final ip = request.connectionInfo?.address.address ?? '';
    if (ip.isNotEmpty) _authFailures.remove(ip);
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final path = request.uri.path;
    try {
      if (request.method == 'OPTIONS') {
        _applyCors(request, request.response);
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }

      if (!publicPaths.contains(path)) {
        if (_authRateLimited(request)) {
          _json(request, HttpStatus.tooManyRequests, {
            'status': 'error',
            'error': 'Too many failed authentication attempts',
          });
          return;
        }
        if (!_isAuthorized(request)) {
          _recordAuthFailure(request);
          _json(request, HttpStatus.unauthorized, {
            'status': 'error',
            'error': 'Pairing token required',
          });
          return;
        }
        _clearAuthFailures(request);
      }

      // WebSocket remote session (screen stream + input + commands)
      if (request.method == 'GET' &&
          path == '/ws/session' &&
          WebSocketTransformer.isUpgradeRequest(request)) {
        if (_sessionSockets.length >= maxSessionSockets) {
          _json(request, HttpStatus.serviceUnavailable, {
            'status': 'error',
            'error': 'Too many remote sessions',
          });
          return;
        }
        await _handleSessionSocket(request);
        return;
      }

      switch ('${request.method} $path') {
        case 'GET /health':
          _json(request, HttpStatus.ok, _healthPayload());
          return;
        case 'GET /api/discovery':
          _json(request, HttpStatus.ok, _discoveryPayload());
          return;
        case 'GET /api/approvals':
          _json(request, HttpStatus.ok, {'pending': pendingApprovals});
          return;
        case 'GET /api/events':
          await _handleEventStream(request);
          return;
        case 'GET /api/store/memory':
          _json(request, HttpStatus.ok, _memoryPayload());
          return;
        case 'GET /api/store/workflows':
          _json(request, HttpStatus.ok, _workflowPayload());
          return;
        case 'POST /test-tool':
          await _handleTestTool(request);
          return;
      }

      // Approval decision: POST /api/approvals/<id>/decision or /api/approvals/<id>
      final approvalMatch = RegExp(r'^/api/approvals/([^/]+)(?:/decision)?$')
          .firstMatch(path);
      if (approvalMatch != null && request.method == 'POST') {
        await _handleApprovalDecision(
          request,
          Uri.decodeComponent(approvalMatch.group(1)!),
        );
        return;
      }

      _json(request, HttpStatus.notFound, {
        'status': 'error',
        'error': 'Unknown endpoint: ${request.method} $path',
      });
    } catch (e, st) {
      _log.severe('Unhandled bridge request error on $path', e, st);
      _json(request, HttpStatus.internalServerError, {
        'status': 'error',
        'error': 'Internal server error',
      });
    }
  }

  void _applyCors(HttpRequest request, HttpResponse response) {
    final origin = request.headers.value('origin');
    final isLoopback = origin != null &&
        (origin.startsWith('http://127.0.0.1') ||
            origin.startsWith('http://localhost') ||
            origin.startsWith('https://127.0.0.1') ||
            origin.startsWith('https://localhost'));
    if (publicPaths.contains(request.uri.path)) {
      response.headers.set('Access-Control-Allow-Origin', '*');
    } else if (isLoopback) {
      response.headers.set('Access-Control-Allow-Origin', origin);
      response.headers.set('Vary', 'Origin');
    }
    response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, POST, OPTIONS, HEAD',
    );
    response.headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, X-Requested-With, X-Zen-Timestamp, X-Zen-Signature, '
      'X-Zen-Auth-Token',
    );
  }

  void _json(HttpRequest request, int status, Map<String, dynamic> body) {
    final response = request.response;
    _applyCors(request, response);
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    unawaited(response.close().catchError((_) => response));
  }

  Map<String, dynamic> _healthPayload() {
    final uptime = _startedAt == null
        ? 0
        : DateTime.now().difference(_startedAt!).inSeconds;
    return {
      'status': 'ok',
      'service': serviceName,
      'version': version,
      'platform': platform,
      'hostname': hostname,
      'uptime_seconds': uptime,
      'pending_approvals': _pendingApprovals.length,
      'tls': tlsEnabled,
      if (tlsEnabled) 'tls_fingerprint': tlsFingerprint,
      'tls_port': _tlsPort,
      'plain_port': _plainPort,
    };
  }

  Map<String, dynamic> _discoveryPayload() {
    final port = boundPort ?? preferredPort;
    final ip = _lanIp ?? '127.0.0.1';
    return {
      'service': serviceName,
      'version': version,
      'hostname': hostname,
      'platform': platform,
      'port': port,
      'ip': ip,
      'url': '${tlsEnabled ? 'https' : 'http'}://$ip:$port',
      'tls': tlsEnabled,
      if (tlsEnabled) 'tls_fingerprint': tlsFingerprint,
      if (_plainPort != null) 'plain_url': 'http://$ip:$_plainPort',
      if (_plainPort != null) 'plain_port': _plainPort,
    };
  }

  Map<String, dynamic> _memoryPayload() {
    final memories = database
        .listMemories()
        .map((row) => {
              'key': row['key'],
              'value': row['value'],
              'category': row['category'] ?? 'general',
            })
        .toList();
    return {'memories': memories};
  }

  Map<String, dynamic> _workflowPayload() {
    final workflows = database.listWorkflows().map((row) {
      var steps = row['steps'];
      if (steps is String) {
        try {
          steps = jsonDecode(steps);
        } catch (_) {
          steps = <dynamic>[];
        }
      }
      return {
        'name': row['name'],
        'description': row['description'],
        'steps': steps ?? <dynamic>[],
      };
    }).toList();
    return {'workflows': workflows};
  }

  // ── SSE event stream ──────────────────────────────────────────────────────

  Future<void> _handleEventStream(HttpRequest request) async {
    if (_sseClients.length >= maxSseClients) {
      _json(request, HttpStatus.serviceUnavailable, {
        'status': 'error',
        'error': 'Too many event stream subscribers',
      });
      return;
    }
    final response = request.response;
    _applyCors(request, response);
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType('text', 'event-stream');
    response.headers.set('Cache-Control', 'no-cache');
    response.headers.set('Connection', 'keep-alive');
    response.headers.set('X-Accel-Buffering', 'no');

    _sseClients.add(response);
    response.write('retry: 3000\n\n');
    response.write(
      'data: ${jsonEncode({'type': 'state', 'data': _healthPayload()})}\n\n',
    );
    await response.flush();

    // Keep the connection open until the client disconnects.
    await response.done.catchError((_) {});
    _sseClients.remove(response);
  }

  void _broadcast(Map<String, dynamic> event) {
    final payload = 'data: ${jsonEncode(event)}\n\n';
    for (final client in List<HttpResponse>.of(_sseClients)) {
      try {
        client.write(payload);
      } catch (_) {
        _sseClients.remove(client);
      }
    }
  }

  // ── Remote tool execution with approval gating ────────────────────────────

  bool _requiresApproval(String tool, Map<String, dynamic> args) {
    if (tool == 'computer_use') {
      // Exact-match only: substring matching would let dangerous actions
      // like "capture_and_delete" or "thread" (contains "read") skip the
      // approval gate.
      final action = (args['action'] ?? 'click')
          .toString()
          .toLowerCase()
          .trim();
      return !_computerUseSafeActions.contains(action);
    }
    return dangerousRemoteTools.contains(tool);
  }

  Future<void> _handleTestTool(HttpRequest request) async {
    Map<String, dynamic> body;
    try {
      final raw = await utf8.decoder.bind(request).join();
      final decoded = jsonDecode(raw.isEmpty ? '{}' : raw);
      body = decoded is Map<String, dynamic>
          ? decoded
          : <String, dynamic>{};
    } catch (e) {
      _json(request, HttpStatus.badRequest, {
        'status': 'error',
        'error': 'Invalid JSON body: $e',
      });
      return;
    }

    final tool = (body['tool'] ?? body['name'])?.toString() ?? '';
    var rawArgs = body['args'] ?? body['arguments'];
    if (rawArgs is String) {
      try {
        rawArgs = jsonDecode(rawArgs);
      } catch (_) {}
    }
    final args = rawArgs is Map<String, dynamic>
        ? rawArgs
        : rawArgs is Map
            ? Map<String, dynamic>.from(rawArgs)
            : <String, dynamic>{};

    if (tool.isEmpty) {
      _json(request, HttpStatus.badRequest, {
        'status': 'error',
        'error': 'Tool name is required',
      });
      return;
    }

    // Prevent delegation loops: a remote delegate_to_pc would re-enter this
    // daemon through the local PcBridgeClient and recurse indefinitely.
    if (tool == 'delegate_to_pc') {
      _json(request, HttpStatus.ok, {
        'status': 'error',
        'error': 'delegate_to_pc cannot be delegated to the local bridge',
      });
      return;
    }

    final result = await _executeRemoteTool(tool, args);
    _json(request, HttpStatus.ok, result);
  }

  /// Runs a remote-originated tool call through the approval gate and the
  /// wired [toolExecutor]. Shared by `/test-tool` and WebSocket session
  /// `command` messages.
  Future<Map<String, dynamic>> _executeRemoteTool(
    String tool,
    Map<String, dynamic> args,
  ) async {
    if (_requiresApproval(tool, args)) {
      final approved = await _requestApproval(tool, args);
      if (!approved) {
        _broadcast({
          'type': 'tool_call',
          'data': {'tool': tool, 'status': 'denied'},
        });
        return {
          'status': 'denied',
          'error': 'Remote tool call denied or timed out pending approval',
          'tool': tool,
        };
      }
      if (tool == 'run_shell_command' ||
          tool == 'shizuku_execute' ||
          tool == 'computer_use') {
        args = Map<String, dynamic>.from(args)..['confirmed'] = true;
      }
    }

    final executor = toolExecutor;
    if (executor == null) {
      return {
        'status': 'error',
        'error': 'Assistant dispatcher is not ready yet',
      };
    }

    Map<String, dynamic> result;
    try {
      result = await executor(tool, args);
    } catch (e) {
      result = {'status': 'error', 'error': e.toString()};
    }

    _broadcast({
      'type': 'tool_call',
      'data': {
        'tool': tool,
        'status': result['status']?.toString() ?? 'completed',
      },
    });
    return result;
  }

  Future<bool> _requestApproval(
    String tool,
    Map<String, dynamic> args,
  ) async {
    final id = 'appr_${DateTime.now().microsecondsSinceEpoch}';
    final approval = _PendingApproval(
      id: id,
      tool: tool,
      args: args,
      createdAt: DateTime.now(),
    );
    _pendingApprovals[id] = approval;
    _broadcast({'type': 'approval_request', 'data': approval.toJson()});

    try {
      return await approval.completer.future.timeout(
        approvalTimeout,
        onTimeout: () => false,
      );
    } finally {
      _pendingApprovals.remove(id);
    }
  }

  Future<void> _handleApprovalDecision(
    HttpRequest request,
    String approvalId,
  ) async {
    Map<String, dynamic> body;
    try {
      final raw = await utf8.decoder.bind(request).join();
      final decoded = jsonDecode(raw.isEmpty ? '{}' : raw);
      body = decoded is Map<String, dynamic>
          ? decoded
          : <String, dynamic>{};
    } catch (_) {
      body = <String, dynamic>{};
    }

    final approval = _pendingApprovals[approvalId];
    if (approval == null) {
      _json(request, HttpStatus.notFound, {
        'status': 'error',
        'error': 'Unknown or expired approval id: $approvalId',
      });
      return;
    }

    final approved = body['approved'] == true || body['approved'] == 'true';
    if (!approval.completer.isCompleted) {
      approval.completer.complete(approved);
    }
    _broadcast({
      'type': 'approval_resolved',
      'data': {'id': approvalId, 'approved': approved},
    });
    _json(request, HttpStatus.ok, {'status': 'resolved', 'approved': approved});
  }

  // ── WebSocket remote session (screen stream + input + commands) ───────────
  //
  // Protocol (JSON text frames):
  //   C→S {type:'subscribe_screen', fps} / {type:'unsubscribe_screen'}
  //   C→S {type:'input', id, action, ...args}
  //   C→S {type:'command', id, tool, args}
  //   C→S {type:'ping'}
  //   S→C {type:'session_info'|'screen_frame'|'input_result'|'command_result'|
  //        'pong'|'error', ...}

  Future<void> _handleSessionSocket(HttpRequest request) async {
    WebSocket socket;
    try {
      socket = await WebSocketTransformer.upgrade(request);
    } catch (_) {
      return;
    }
    _sessionSockets.add(socket);
    socket.add(jsonEncode({
      'type': 'session_info',
      'data': {
        'hostname': hostname,
        'platform': platform,
        'port': boundPort,
      },
    }));

    try {
      await for (final message in socket) {
        if (message is! String) continue;
        Map<String, dynamic> msg;
        try {
          final decoded = jsonDecode(message);
          msg = decoded is Map<String, dynamic>
              ? decoded
              : <String, dynamic>{};
        } catch (_) {
          continue;
        }
        await _handleSessionMessage(socket, msg);
      }
    } catch (e, st) {
      // Socket closed or errored
      _log.fine('Session socket ended', e, st);
    } finally {
      _sessionSockets.remove(socket);
      _screenSubscribers.remove(socket);
      syncHost.removeSocket(socket);
      _stopFramePumpIfIdle();
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  Future<void> _handleSessionMessage(
    WebSocket socket,
    Map<String, dynamic> msg,
  ) async {
    final type = msg['type']?.toString() ?? '';
    switch (type) {
      case 'subscribe_screen':
        final fps = (msg['fps'] as num?)?.toInt();
        if (fps != null && fps > 0 && fps <= 15) {
          _sessionFps = fps;
        }
        if (!_screenSubscribers.contains(socket) &&
            _screenSubscribers.length >= maxScreenSubscribers) {
          socket.add(jsonEncode({
            'type': 'error',
            'error': 'Too many screen subscribers',
          }));
          break;
        }
        _screenSubscribers.add(socket);
        _ensureFramePump();
        socket.add(jsonEncode({
          'type': 'session_info',
          'data': {'screen_subscribed': true, 'fps': _sessionFps},
        }));
        break;
      case 'unsubscribe_screen':
        _screenSubscribers.remove(socket);
        _stopFramePumpIfIdle();
        break;
      case 'input':
        final id = msg['id']?.toString();
        final action = msg['action']?.toString() ?? '';
        final rawArgs = msg['args'];
        final args = rawArgs is Map<String, dynamic>
            ? rawArgs
            : rawArgs is Map
                ? Map<String, dynamic>.from(rawArgs)
                : <String, dynamic>{};

        if (action.isEmpty) {
          socket.add(jsonEncode({
            'type': 'input_result',
            if (id != null) 'id': id,
            'success': false,
          }));
          break;
        }

        final privacyDecision = await _evaluateRemoteInputPrivacy(args);
        if (privacyDecision != null) {
          socket.add(jsonEncode({
            'type': 'input_result',
            if (id != null) 'id': id,
            'success': false,
            'security_alert': privacyDecision,
          }));
          break;
        }

        final remoteArgs = <String, dynamic>{'action': action, ...args};
        final approved = await _requestApproval('remote_input', remoteArgs);
        if (!approved) {
          socket.add(jsonEncode({
            'type': 'input_result',
            if (id != null) 'id': id,
            'success': false,
            'denied': true,
          }));
          break;
        }

        final handler = inputHandler;
        var success = false;
        if (handler != null && action.isNotEmpty) {
          try {
            success = await handler(action, args);
          } catch (e, st) {
            _log.warning(
              'Remote input handler failed for "$action"',
              e,
              st,
            );
            success = false;
          }
        }
        socket.add(jsonEncode({
          'type': 'input_result',
          if (id != null) 'id': id,
          'success': success,
        }));
        break;
      case 'command':
        final id = msg['id']?.toString();
        final tool = msg['tool']?.toString() ?? '';
        final rawArgs = msg['args'];
        final args = rawArgs is Map<String, dynamic>
            ? rawArgs
            : rawArgs is Map
                ? Map<String, dynamic>.from(rawArgs)
                : <String, dynamic>{};
        if (tool.isEmpty || tool == 'delegate_to_pc') {
          socket.add(jsonEncode({
            'type': 'command_result',
            if (id != null) 'id': id,
            'result': {
              'status': 'error',
              'error': tool.isEmpty
                  ? 'Tool name is required'
                  : 'delegate_to_pc cannot be delegated to the local bridge',
            },
          }));
          break;
        }
        final result = await _executeRemoteTool(tool, args);
        socket.add(jsonEncode({
          'type': 'command_result',
          if (id != null) 'id': id,
          'result': result,
        }));
        break;
      case 'ping':
        socket.add(jsonEncode({'type': 'pong'}));
        break;
      default:
        // Sync-layer protocol messages (sync.hello, sync.<layer>.<op>).
        if (await syncHost.handleMessage(socket, msg)) break;
        socket.add(jsonEncode({
          'type': 'error',
          'error': 'Unknown session message type: $type',
        }));
    }
  }

  void _ensureFramePump() {
    if (_frameTimer != null) return;
    final intervalMs = (1000 / _sessionFps).round().clamp(66, 1000).toInt();
    _frameTimer = Timer.periodic(
      Duration(milliseconds: intervalMs),
      (_) => unawaited(_pumpScreenFrame()),
    );
  }

  void _stopFramePumpIfIdle() {
    if (_screenSubscribers.isEmpty) {
      _frameTimer?.cancel();
      _frameTimer = null;
    }
  }

  Future<String?> _evaluateRemoteInputPrivacy(
    Map<String, dynamic> args,
  ) async {
    final privacyGuard = guard;
    if (privacyGuard == null) return null;
    final windowsProvider = desktopWindowsProvider;
    if (windowsProvider == null) return null;
    List<Map<String, dynamic>> windows;
    try {
      windows = await windowsProvider();
    } catch (e, st) {
      _log.warning('Remote input privacy check failed', e, st);
      return 'Unable to verify desktop privacy state; remote input denied.';
    }
    final targetPid = (args['pid'] as num?)?.toInt();
    final targetWindowId = args['window_id'] ?? args['windowId'];
    final decision = privacyGuard.evaluateDesktopWindows(
      windows,
      targetPid: targetPid,
      targetWindowId: targetWindowId,
    );
    return decision.isBlocked ? decision.reason : null;
  }

  Future<void> _pumpScreenFrame() async {
    if (_frameCaptureInFlight ||
        _screenSubscribers.isEmpty ||
        screenFrameProvider == null) {
      return;
    }
    _frameCaptureInFlight = true;
    try {
      var bytes = await screenFrameProvider!();
      if (bytes == null || bytes.isEmpty) return;
      final windowsProvider = desktopWindowsProvider;
      final desktopWindows =
          windowsProvider == null ? null : await windowsProvider();
      final privacyGuard = guard;
      if (privacyGuard != null) {
        final decision = desktopWindows == null
            ? const SecurityDecision(isBlocked: false)
            : privacyGuard.evaluateDesktopWindows(desktopWindows);
        if (decision.isBlocked) {
          bytes = SensitiveAppGuard.generateBlackoutJpeg();
        }
      }
      if (bytes.isEmpty) return;
      final payload = jsonEncode({
        'type': 'screen_frame',
        'data': base64Encode(bytes),
        'ts': DateTime.now().millisecondsSinceEpoch,
      });
      for (final socket in List<WebSocket>.of(_screenSubscribers)) {
        try {
          socket.add(payload);
        } catch (_) {
          _screenSubscribers.remove(socket);
        }
      }
      _stopFramePumpIfIdle();
    } catch (e, st) {
      // Frame capture failures are non-fatal; the pump retries next tick.
      _log.fine('Screen frame pump failed', e, st);
    } finally {
      _frameCaptureInFlight = false;
    }
  }

  // ── UDP LAN discovery responder ───────────────────────────────────────────

  Future<void> _startDiscoveryResponder() async {
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
      );
      socket.broadcastEnabled = true;
      _discoverySocket = socket;
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        if (datagram == null) return;
        try {
          if (utf8.decode(datagram.data) == discoveryMagic) {
            socket.send(
              utf8.encode(jsonEncode(_discoveryPayload())),
              datagram.address,
              datagram.port,
            );
          }
        } catch (_) {}
      });
    } catch (_) {
      // Discovery responder is best-effort; the HTTP bridge still works.
      _discoverySocket = null;
    }
  }

  static Future<List<String>> _detectLanIps() async {
    final ips = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback) ips.add(addr.address);
        }
      }
    } catch (_) {}
    if (ips.isEmpty) ips.add('127.0.0.1');
    return ips;
  }
}

class _PendingApproval {
  final String id;
  final String tool;
  final Map<String, dynamic> args;
  final DateTime createdAt;
  final Completer<bool> completer = Completer<bool>();

  _PendingApproval({
    required this.id,
    required this.tool,
    required this.args,
    required this.createdAt,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'tool': tool,
        'args': args,
        'created_at': createdAt.millisecondsSinceEpoch,
        'requested_by': 'remote',
      };
}
