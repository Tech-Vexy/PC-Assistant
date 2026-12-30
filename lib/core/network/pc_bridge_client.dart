import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';
import '../database/local_database.dart';
import '../security/sensitive_app_guard.dart';
import 'tls_pinning.dart';

/// Client bridge connecting Device Assistant to the desktop PC Voice Assistant
/// server (Node.js + DuckDB on port 3000, Tailscale/WireGuard peer IP, or
/// E2E-signed WebSocket relay) for cross-device delegation, visual 1-tap
/// approvals, memory synchronization, and workflow execution.
class PcBridgeClient {
  final String serverUrl;
  final String? relayWebSocketUrl;
  final String? signingSecret;

  /// Optional pairing token presented to hosts that require authentication
  /// (`X-Zen-Auth-Token` header on REST/SSE and the WS handshake).
  final String? authToken;

  /// SHA-256 fingerprint (lowercase hex) of the server's TLS certificate,
  /// as advertised in discovery (`tls_fingerprint`). When [serverUrl] is
  /// `https://` and this is set, self-signed certificates are accepted only
  /// when their DER fingerprint matches — MITM-safe pinning for the
  /// daemon's auto-generated cert. Ignored for `http://` URLs.
  final String? serverCertFingerprint;
  final SensitiveAppGuard? _guard;
  final http.Client _httpClient;
  final WebSocketChannel Function(Uri uri)? _wsConnector;

  PcBridgeClient({
    required this.serverUrl,
    this.relayWebSocketUrl,
    this.signingSecret,
    this.authToken,
    this.serverCertFingerprint,
    SensitiveAppGuard? guard,
    http.Client? httpClient,
    WebSocketChannel Function(Uri uri)? wsConnector,
  })  : _guard = guard,
        _httpClient = httpClient ?? _defaultHttpClient(serverUrl, serverCertFingerprint),
        _wsConnector = wsConnector;

  /// Default HTTP client: plain [http.Client] for `http://` URLs; for
  /// `https://` with a pinned fingerprint, an [IOClient] that only accepts
  /// the matching self-signed certificate.
  static http.Client _defaultHttpClient(String url, String? fingerprint) {
    final pinned = createPinnedHttpClient(fingerprint);
    if (pinned != null && url.trimLeft().toLowerCase().startsWith('https')) {
      return pinned;
    }
    return http.Client();
  }

  /// Fresh client for long-lived streams (SSE) honoring the same pinning.
  http.Client _newStreamClient() =>
      _defaultHttpClient(serverUrl, serverCertFingerprint);

  /// Returns `true` when [serverUrl] targets a Tailscale (`100.x.y.z` /
  /// `.ts.net`) or WireGuard off-LAN peer rather than loopback/mDNS.
  bool get isOffLanPeerEndpoint {
    final uri = Uri.tryParse(serverUrl);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    if (host.endsWith('.ts.net')) return true;
    final parts = host.split('.');
    if (parts.length == 4) {
      final first = int.tryParse(parts[0]);
      final second = int.tryParse(parts[1]);
      if (first == 100 && second != null && second >= 64 && second <= 127) {
        return true;
      }
    }
    return relayWebSocketUrl != null && relayWebSocketUrl!.trim().isNotEmpty;
  }

  Map<String, String> _signedHeaders([String bodyPayload = '']) {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'X-Requested-With': 'pc-assistant-agent',
    };
    if (authToken != null && authToken!.isNotEmpty) {
      headers['X-Zen-Auth-Token'] = authToken!;
    }
    final secret = signingSecret;
    if (secret != null && secret.isNotEmpty) {
      final ts = DateTime.now().millisecondsSinceEpoch.toString();
      final mac = Hmac(sha256, utf8.encode(secret))
          .convert(utf8.encode('$ts.$bodyPayload'))
          .toString();
      headers['X-Zen-Timestamp'] = ts;
      headers['X-Zen-Signature'] = mac;
    }
    return headers;
  }

  Map<String, String> get _headers => _signedHeaders();

  /// Signs a JSON relay message envelope using HMAC-SHA256 (`signingSecret`)
  /// with timestamp + random nonce for off-LAN cellular replay protection.
  Map<String, dynamic> signEnvelope(
    Map<String, dynamic> payload, {
    int? timestampMs,
    String? nonce,
  }) {
    final ts = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    final resolvedNonce = nonce ?? _generateNonce();
    final canonicalPayload = jsonEncode(payload);
    final secret = signingSecret ?? '';
    final signature = Hmac(sha256, utf8.encode(secret))
        .convert(utf8.encode('$ts.$resolvedNonce.$canonicalPayload'))
        .toString();
    return {
      'timestamp': ts,
      'nonce': resolvedNonce,
      'payload': payload,
      'signature': signature,
    };
  }

  /// Bounded replay cache for verified envelope nonces. Envelopes remain
  /// valid for `maxSkew`; without this, a captured envelope could be
  /// re-submitted within that window.
  final Set<String> _seenNonces = <String>{};
  static const int _maxSeenNonces = 2048;

  /// Verifies an E2E-signed relay envelope against `signingSecret` and checks
  /// that the timestamp falls within [maxSkew]. Each nonce is accepted at
  /// most once.
  bool verifySignedEnvelope(
    Map<String, dynamic> envelope, {
    Duration maxSkew = const Duration(minutes: 5),
    int? nowEpochMs,
  }) {
    final secret = signingSecret;
    if (secret == null || secret.isEmpty) return false;
    final ts = (envelope['timestamp'] as num?)?.toInt();
    final nonce = envelope['nonce']?.toString();
    final sig = envelope['signature']?.toString();
    final payload = envelope['payload'];
    if (ts == null ||
        nonce == null ||
        sig == null ||
        payload is! Map<String, dynamic>) {
      return false;
    }
    final now = nowEpochMs ?? DateTime.now().millisecondsSinceEpoch;
    if ((now - ts).abs() > maxSkew.inMilliseconds) {
      return false;
    }
    if (_seenNonces.contains(nonce)) {
      return false; // replayed nonce
    }
    final canonicalPayload = jsonEncode(payload);
    final expected = Hmac(sha256, utf8.encode(secret))
        .convert(utf8.encode('$ts.$nonce.$canonicalPayload'))
        .toString();
    if (!_constantTimeEquals(sig, expected)) {
      return false;
    }
    _seenNonces.add(nonce);
    if (_seenNonces.length > _maxSeenNonces) {
      _seenNonces.remove(_seenNonces.first);
    }
    return true;
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static String _generateNonce() {
    final rng = Random.secure();
    final bytes = List<int>.generate(12, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes);
  }

  /// Crops a target UI element region from a raw RGBA desktop frame buffer and
  /// encodes it as a compact 24-bit BMP thumbnail for 1-tap mobile approvals.
  ///
  /// Enforces Zero-Leak pre-encode redaction: if [guard] detects a sensitive
  /// desktop window or mobile package, [rgbaBuffer] is zeroed in-place BEFORE
  /// cropping or encoding and `null` is returned.
  static Uint8List? cropThumbnailFromRgbaPreEncode({
    required Uint8List rgbaBuffer,
    required int frameWidth,
    required int frameHeight,
    required int cropX,
    required int cropY,
    required int cropWidth,
    required int cropHeight,
    SensitiveAppGuard? guard,
    String? activePackage,
    List<Map<String, dynamic>>? desktopWindows,
  }) {
    if (guard != null &&
        guard.redactRawFrameBufferInPlace(
          rgbaBuffer,
          packageName: activePackage,
          desktopWindows: desktopWindows,
        )) {
      return null;
    }
    if (frameWidth <= 0 ||
        frameHeight <= 0 ||
        rgbaBuffer.length < frameWidth * frameHeight * 4) {
      return null;
    }

    final x0 = cropX.clamp(0, frameWidth - 1);
    final y0 = cropY.clamp(0, frameHeight - 1);
    final w = cropWidth.clamp(1, frameWidth - x0);
    final h = cropHeight.clamp(1, frameHeight - y0);

    final rowStride = ((w * 3 + 3) ~/ 4) * 4;
    final pixelDataSize = rowStride * h;
    final fileSize = 54 + pixelDataSize;
    final bmp = ByteData(fileSize);

    // BMP File Header (14 bytes)
    bmp.setUint8(0, 0x42); // 'B'
    bmp.setUint8(1, 0x4D); // 'M'
    bmp.setUint32(2, fileSize, Endian.little);
    bmp.setUint32(10, 54, Endian.little);

    // DIB BITMAPINFOHEADER (40 bytes)
    bmp.setUint32(14, 40, Endian.little);
    bmp.setInt32(18, w, Endian.little);
    bmp.setInt32(22, -h, Endian.little); // top-down scanlines
    bmp.setUint16(26, 1, Endian.little);
    bmp.setUint16(28, 24, Endian.little);
    bmp.setUint32(34, pixelDataSize, Endian.little);

    final out = bmp.buffer.asUint8List();
    for (var row = 0; row < h; row++) {
      final srcY = y0 + row;
      final dstRowOffset = 54 + row * rowStride;
      for (var col = 0; col < w; col++) {
        final srcIdx = (srcY * frameWidth + (x0 + col)) * 4;
        final dstIdx = dstRowOffset + col * 3;
        out[dstIdx] = rgbaBuffer[srcIdx + 2]; // B
        out[dstIdx + 1] = rgbaBuffer[srcIdx + 1]; // G
        out[dstIdx + 2] = rgbaBuffer[srcIdx]; // R
      }
    }
    return out;
  }

  Map<String, dynamic> _sanitizeApprovalItem(Map<String, dynamic> raw) {
    final copy = Map<String, dynamic>.from(raw);
    final thumb = copy['thumbnail_base64'] ??
        copy['element_thumbnail_base64'] ??
        copy['screenshot_crop_base64'];
    if (thumb is String && thumb.isNotEmpty) {
      copy['thumbnail_base64'] = thumb;
    }

    if (_guard != null) {
      final winDecision = _guard.evaluateDesktopWindow(
        appName: copy['app_name']?.toString(),
        processName: copy['process_name']?.toString(),
        windowTitle: copy['window_title']?.toString(),
      );
      if (winDecision.isBlocked) {
        copy.remove('thumbnail_base64');
        copy.remove('element_thumbnail_base64');
        copy.remove('screenshot_crop_base64');
        copy['thumbnail_redacted'] = true;
      }
    }
    return copy;
  }

  /// Checks the health and resource metrics of the PC Assistant server
  Future<Map<String, dynamic>> checkHealth() async {
    try {
      final res = await _httpClient
          .get(
            Uri.parse('$serverUrl/health'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 4));

      if (res.statusCode == 200) {
        return {
          'connected': true,
          'status': 'ok',
          'data': jsonDecode(res.body),
        };
      }
      return {
        'connected': false,
        'status': 'http_${res.statusCode}',
        'error': res.body,
      };
    } catch (e) {
      return {
        'connected': false,
        'status': 'unreachable',
        'error': e.toString(),
      };
    }
  }

  /// Delegates execution of a desktop tool to the PC server (e.g. computer_use, terminal, media)
  Future<Map<String, dynamic>> delegateTool({
    required String tool,
    required Map<String, dynamic> args,
  }) async {
    try {
      final bodyStr = jsonEncode({
        'tool': tool,
        'args': args,
      });
      final res = await _httpClient
          .post(
            Uri.parse('$serverUrl/test-tool'),
            headers: _signedHeaders(bodyStr),
            body: bodyStr,
          )
          .timeout(const Duration(seconds: 30));

      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      return {
        'status': 'error',
        'error': 'PC Assistant server error [${res.statusCode}]: ${res.body}',
      };
    } catch (e) {
      return {
        'status': 'error',
        'error': 'Failed to reach PC server at $serverUrl: $e',
      };
    }
  }

  /// Fetches currently pending dangerous tool approvals from the PC Assistant server
  Future<List<Map<String, dynamic>>> fetchPendingApprovals() async {
    try {
      final res = await _httpClient
          .get(
            Uri.parse('$serverUrl/api/approvals'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 4));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final list = (data['pending'] as List<dynamic>?) ?? [];
        return list
            .whereType<Map<String, dynamic>>()
            .map(_sanitizeApprovalItem)
            .toList();
      }
      return [];
    } catch (_) {
      return [];
    }
  }

  /// Streams real-time Server-Sent Events (SSE) from the PC Assistant server
  /// Emits maps representing parsed JSON events, such as 'approval_request',
  /// 'approval_resolved', 'transcript_delta', etc.
  Stream<Map<String, dynamic>> listenToEvents() async* {
    http.Client? client;
    try {
      client = _newStreamClient();
      final request = http.Request('GET', Uri.parse('$serverUrl/api/events'));
      request.headers.addAll({
        'Accept': 'text/event-stream',
        'Cache-Control': 'no-cache',
        'X-Requested-With': 'pc-assistant-mobile',
        if (authToken != null && authToken!.isNotEmpty)
          'X-Zen-Auth-Token': authToken!,
      });

      final response = await client.send(request);
      if (response.statusCode != 200) {
        client.close();
        return;
      }

      await for (final line
          in response.stream.toStringStream().transform(const LineSplitter())) {
        final trimmed = line.trim();
        if (trimmed.startsWith('data:')) {
          final jsonStr = trimmed.substring(5).trim();
          if (jsonStr.isNotEmpty) {
            try {
              final parsed = jsonDecode(jsonStr);
              if (parsed is Map<String, dynamic>) {
                yield parsed;
              }
            } catch (_) {
              // Ignore non-json lines
            }
          }
        }
      }
    } catch (_) {
      // Stream disconnected
    } finally {
      client?.close();
    }
  }

  /// Resolves a pending dangerous action approval on the PC Assistant server
  Future<bool> resolveApproval({
    required String approvalId,
    required bool approved,
    String note = 'via Device Assistant companion',
  }) async {
    try {
      final bodyStr = jsonEncode({
        'approved': approved,
        'note': note,
      });
      final res = await _httpClient
          .post(
            Uri.parse('$serverUrl/api/approvals/$approvalId/decision'),
            headers: _signedHeaders(bodyStr),
            body: bodyStr,
          )
          .timeout(const Duration(seconds: 5));

      if (res.statusCode == 200) return true;

      // Fallback: try POST /api/approvals/:id directly
      final fallbackRes = await _httpClient
          .post(
            Uri.parse('$serverUrl/api/approvals/$approvalId'),
            headers: _signedHeaders(bodyStr),
            body: bodyStr,
          )
          .timeout(const Duration(seconds: 5));

      return fallbackRes.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Pulls memories from the PC Assistant DuckDB store and merges into local encrypted SQLite
  Future<Map<String, dynamic>> syncMemories(LocalDatabase localDb) async {
    try {
      final res = await _httpClient
          .get(
            Uri.parse('$serverUrl/api/store/memory'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 8));

      if (res.statusCode != 200) {
        return {
          'status': 'error',
          'error': 'Server responded ${res.statusCode}'
        };
      }

      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final remoteList = (data['memories'] as List<dynamic>?) ?? [];

      int synced = 0;
      for (final item in remoteList) {
        if (item is Map<String, dynamic>) {
          final key = item['key'] as String?;
          final val = item['value'] as String?;
          final cat = (item['category'] as String?) ?? 'general';

          if (key != null && val != null) {
            localDb.remember(key, val, category: cat);
            synced++;
          }
        }
      }

      return {
        'status': 'success',
        'synced_count': synced,
        'remote_total': remoteList.length,
      };
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Pulls workflows from the PC Assistant DuckDB store and merges into local encrypted SQLite
  Future<Map<String, dynamic>> syncWorkflows(LocalDatabase localDb) async {
    try {
      final res = await _httpClient
          .get(
            Uri.parse('$serverUrl/api/store/workflows'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 8));

      if (res.statusCode != 200) {
        return {
          'status': 'error',
          'error': 'Server responded ${res.statusCode}'
        };
      }

      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final remoteList = (data['workflows'] as List<dynamic>?) ?? [];

      int synced = 0;
      for (final item in remoteList) {
        if (item is Map<String, dynamic>) {
          final name = item['name'] as String?;
          final desc = item['description'] as String?;
          final stepsRaw = item['steps'];

          List<Map<String, dynamic>> steps = [];
          if (stepsRaw is List) {
            steps = stepsRaw.cast<Map<String, dynamic>>();
          } else if (stepsRaw is String) {
            try {
              steps =
                  (jsonDecode(stepsRaw) as List).cast<Map<String, dynamic>>();
            } catch (_) {}
          }

          if (name != null) {
            localDb.saveWorkflow(name, description: desc, steps: steps);
            synced++;
          }
        }
      }

      return {
        'status': 'success',
        'synced_count': synced,
        'remote_total': remoteList.length,
      };
    } catch (e) {
      return {'status': 'error', 'error': e.toString()};
    }
  }

  /// Connects to the PC Assistant Server-Sent Events (SSE) stream at /api/events.
  /// Yields decoded event maps: { type: 'state' | 'tool_call' | 'approval_request' | ..., data: {...} }
  Stream<Map<String, dynamic>> subscribeToEvents() async* {
    final client = _newStreamClient();
    try {
      final request = http.Request('GET', Uri.parse('$serverUrl/api/events'));
      request.headers.addAll({
        'Accept': 'text/event-stream',
        'Cache-Control': 'no-cache',
        'X-Requested-With': 'pc-assistant-agent',
        if (authToken != null && authToken!.isNotEmpty)
          'X-Zen-Auth-Token': authToken!,
      });

      final response = await client.send(request);
      if (response.statusCode != 200) {
        yield {
          'type': 'error',
          'error': 'Failed to connect: HTTP ${response.statusCode}'
        };
        return;
      }

      await for (final line
          in response.stream.toStringStream().transform(const LineSplitter())) {
        final trimmed = line.trim();
        if (trimmed.startsWith('data:')) {
          final payload = trimmed.substring(5).trim();
          if (payload.isNotEmpty) {
            try {
              final decoded = jsonDecode(payload);
              if (decoded is Map<String, dynamic>) {
                if (decoded['type'] == 'approval_request' &&
                    decoded['data'] is Map<String, dynamic>) {
                  decoded['data'] = _sanitizeApprovalItem(
                    decoded['data'] as Map<String, dynamic>,
                  );
                }
                yield decoded;
              }
            } catch (_) {}
          }
        }
      }
    } catch (e) {
      yield {'type': 'error', 'error': e.toString()};
    } finally {
      client.close();
    }
  }

  /// Lists pending dangerous tool approval requests from the PC server.
  Future<List<Map<String, dynamic>>> getPendingApprovals() async {
    try {
      final res = await _httpClient
          .get(
            Uri.parse('$serverUrl/api/approvals'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 4));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final list = data['pending'] as List<dynamic>? ?? [];
        return list
            .whereType<Map<String, dynamic>>()
            .map(_sanitizeApprovalItem)
            .toList();
      }
    } catch (_) {}
    return [];
  }

  /// Connects to an off-LAN E2E-signed WebSocket relay (`relayWebSocketUrl`)
  /// for cellular cross-device control, yielding verified event payloads.
  Stream<Map<String, dynamic>> subscribeToRelayEvents() async* {
    final url = relayWebSocketUrl?.trim();
    if (url == null || url.isEmpty) return;

    WebSocketChannel? channel;
    try {
      final uri = Uri.parse(url);
      channel = _wsConnector != null
          ? _wsConnector(uri)
          : WebSocketChannel.connect(uri);

      // Authenticate subscription handshake with signed envelope
      if (signingSecret != null && signingSecret!.isNotEmpty) {
        channel.sink.add(
          jsonEncode(
            signEnvelope(const {
              'type': 'mobile_companion_hello',
              'role': 'companion',
            }),
          ),
        );
      }

      await for (final raw in channel.stream) {
        final text = raw is String ? raw : utf8.decode(raw as List<int>);
        try {
          final parsed = jsonDecode(text);
          if (parsed is! Map<String, dynamic>) continue;
          if (signingSecret != null && signingSecret!.isNotEmpty) {
            if (!verifySignedEnvelope(parsed)) continue;
            final inner = parsed['payload'] as Map<String, dynamic>;
            if (inner['type'] == 'approval_request' &&
                inner['data'] is Map<String, dynamic>) {
              inner['data'] = _sanitizeApprovalItem(
                inner['data'] as Map<String, dynamic>,
              );
            }
            yield inner;
          } else {
            yield parsed;
          }
        } catch (_) {}
      }
    } catch (e) {
      yield {'type': 'error', 'error': e.toString()};
    } finally {
      await channel?.sink.close();
    }
  }
}
