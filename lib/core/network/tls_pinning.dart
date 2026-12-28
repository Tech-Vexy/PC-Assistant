import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/io_client.dart' as io_http;
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

// TLS helpers shared by the bridge daemon (server side) and the bridge
// clients (pinning side).
//
// The daemon serves a self-signed or user-provided certificate. Clients do
// not trust a public CA for it — instead they pin the certificate's
// SHA-256 fingerprint (over the DER encoding), which is advertised to
// companion devices inside the plaintext UDP discovery beacon and the
// `/api/discovery` payload (TOFU-style: the first fingerprint seen is the
// one pinned for that host).

/// Lowercase hex SHA-256 of DER-encoded certificate bytes — the value
/// advertised as `tls_fingerprint` and matched by [createPinnedHttpClient].
String sha256FingerprintOfDer(Uint8List der) =>
    sha256.convert(der).toString().toLowerCase();

/// Extracts the first PEM block's DER bytes. Returns `null` when [pem]
/// contains no decodable `-----BEGIN ...-----` section.
Uint8List? derFromPem(String pem) {
  final match = RegExp(
    r'-----BEGIN [A-Z ]+-----([A-Za-z0-9+/=\r\n]+)-----END [A-Z ]+-----',
  ).firstMatch(pem);
  if (match == null) return null;
  try {
    return base64.decode(
      match.group(1)!.replaceAll(RegExp(r'\s'), ''),
    );
  } catch (_) {
    return null;
  }
}

/// SHA-256 fingerprint (lowercase hex) of the first certificate in [pem],
/// or `null` if the PEM cannot be decoded.
String? sha256FingerprintForPem(String pem) {
  final der = derFromPem(pem);
  return der == null ? null : sha256FingerprintOfDer(der);
}

/// Builds an [io_http.IOClient] whose `badCertificateCallback` accepts a
/// certificate only when its DER SHA-256 fingerprint equals
/// [expectedFingerprint] (case-insensitive). Certificates that already
/// chain to a trusted root never reach the callback, so publicly-valid
/// certificates keep working unchanged.
///
/// Returns `null` when [expectedFingerprint] is empty — callers should fall
/// back to a default client in that case.
io_http.IOClient? createPinnedHttpClient(String? expectedFingerprint) {
  final fp = expectedFingerprint?.trim().toLowerCase();
  if (fp == null || fp.isEmpty) return null;
  final inner = HttpClient()
    ..badCertificateCallback = (cert, host, port) =>
        sha256FingerprintOfDer(cert.der) == fp;
  return io_http.IOClient(inner);
}

/// Connects a WebSocket to `wss://` URIs with certificate pinning when
/// [certFingerprint] is provided; otherwise behaves like
/// [WebSocketChannel.connect].
WebSocketChannel connectWebSocketPinned(
  Uri uri, {
  Map<String, String>? headers,
  Iterable<String>? protocols,
  String? certFingerprint,
}) {
  final fp = certFingerprint?.trim();
  if (uri.scheme == 'wss' && fp != null && fp.isNotEmpty) {
    final inner = HttpClient()
      ..badCertificateCallback = (cert, host, port) =>
          sha256FingerprintOfDer(cert.der) == fp.toLowerCase();
    return IOWebSocketChannel.connect(
      uri,
      headers: headers,
      protocols: protocols,
      customClient: inner,
    );
  }
  if (headers != null && headers.isNotEmpty) {
    return IOWebSocketChannel.connect(
      uri,
      headers: headers,
      protocols: protocols,
    );
  }
  return WebSocketChannel.connect(uri, protocols: protocols);
}
