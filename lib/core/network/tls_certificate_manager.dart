import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'tls_pinning.dart';

/// A loaded TLS identity for the bridge daemon: a [SecurityContext] plus
/// the metadata clients need to pin it.
class TlsCertificateMaterial {
  /// Server-side TLS context built from the certificate chain + private key.
  final SecurityContext context;

  /// SHA-256 fingerprint (lowercase hex) over the leaf certificate's DER
  /// encoding — advertised as `tls_fingerprint` for client pinning.
  final String fingerprintSha256;

  /// `true` when the cert came from user-supplied PEM paths rather than the
  /// auto-generated self-signed pair.
  final bool userProvided;

  const TlsCertificateMaterial({
    required this.context,
    required this.fingerprintSha256,
    required this.userProvided,
  });
}

/// Resolves the TLS identity used by [LocalBridgeDaemon].
///
/// Resolution order:
/// 1. Explicit `certificatePath` + `privateKeyPath` (user-provided PEM).
/// 2. `server.crt` / `server.key` already present in [directory].
/// 3. Auto-generate a self-signed pair via the `openssl` CLI into
///    [directory]. Returns `null` when no certificate can be produced —
///    the daemon then serves plaintext only.
///
/// Auto-generated certificates are self-signed with SANs covering
/// `localhost` and every detected LAN IPv4 address; clients authenticate
/// them by fingerprint pinning, not by CA trust.
class TlsCertificateManager {
  /// Loads or generates the daemon's TLS material. Returns `null` when TLS
  /// cannot be established (no user certs and `openssl` unavailable).
  static Future<TlsCertificateMaterial?> resolve({
    required Directory directory,
    String? certificatePath,
    String? privateKeyPath,
    List<String> dnsNames = const ['localhost'],
    List<String> ipAddresses = const [],
  }) async {
    final userCert = certificatePath?.trim();
    final userKey = privateKeyPath?.trim();
    if (userCert != null &&
        userCert.isNotEmpty &&
        userKey != null &&
        userKey.isNotEmpty) {
      return _load(certPath: userCert, keyPath: userKey, userProvided: true);
    }
    // Only one of the pair was supplied — a half-configured TLS identity is
    // almost certainly a mistake; ignore it rather than fail the daemon.
    if ((userCert != null && userCert.isNotEmpty) ||
        (userKey != null && userKey.isNotEmpty)) {
      stderr.writeln(
        'TLS: only one of certificate/key path was provided; '
        'plaintext fallback in effect.',
      );
      return null;
    }

    final certFile = File(p.join(directory.path, 'server.crt'));
    final keyFile = File(p.join(directory.path, 'server.key'));
    if (await certFile.exists() && await keyFile.exists()) {
      final material = await _load(
        certPath: certFile.path,
        keyPath: keyFile.path,
        userProvided: false,
      );
      if (material != null) return material;
      // Corrupt cached pair — regenerate below.
    }

    return _generateSelfSigned(
      directory: directory,
      dnsNames: dnsNames,
      ipAddresses: ipAddresses,
    );
  }

  /// Default on-disk location for the auto-generated pair, alongside the
  /// assistant's other application-support data.
  static Future<Directory> defaultDirectory() async {
    try {
      final support = await getApplicationSupportDirectory();
      return Directory(p.join(support.path, 'assistant_data', 'tls'));
    } catch (_) {
      return Directory(p.join(Directory.systemTemp.path, 'pc-assistant-tls'));
    }
  }

  static Future<TlsCertificateMaterial?> _load({
    required String certPath,
    required String keyPath,
    required bool userProvided,
  }) async {
    try {
      final certPem = await File(certPath).readAsString();
      final fingerprint = sha256FingerprintForPem(certPem);
      if (fingerprint == null) return null;
      final context = SecurityContext()
        ..useCertificateChain(certPath)
        ..usePrivateKey(keyPath);
      return TlsCertificateMaterial(
        context: context,
        fingerprintSha256: fingerprint,
        userProvided: userProvided,
      );
    } catch (e) {
      stderr.writeln(
        'TLS: failed to load certificate pair '
        '($certPath / $keyPath): $e',
      );
      return null;
    }
  }

  static Future<TlsCertificateMaterial?> _generateSelfSigned({
    required Directory directory,
    required List<String> dnsNames,
    required List<String> ipAddresses,
  }) async {
    try {
      await directory.create(recursive: true);
    } catch (_) {
      return null;
    }
    final certFile = File(p.join(directory.path, 'server.crt'));
    final keyFile = File(p.join(directory.path, 'server.key'));

    final san = <String>[
      ...dnsNames.where((d) => d.trim().isNotEmpty).map((d) => 'DNS:$d'),
      ...ipAddresses
          .where((ip) => ip.trim().isNotEmpty)
          .map((ip) => 'IP:${ip.trim()}'),
    ].join(',');

    final args = <String>[
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      keyFile.path,
      '-out',
      certFile.path,
      '-days',
      '3650',
      '-subj',
      '/CN=pc-assistant',
      if (san.isNotEmpty) ...['-addext', 'subjectAltName=$san'],
    ];

    var result = await Process.run('openssl', args);
    if (result.exitCode != 0 && san.isNotEmpty) {
      // Older OpenSSL without -addext support: retry without SANs.
      result = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-keyout',
        keyFile.path,
        '-out',
        certFile.path,
        '-days',
        '3650',
        '-subj',
        '/CN=pc-assistant',
      ]);
    }
    if (result.exitCode != 0) {
      stderr.writeln(
        'TLS: openssl self-signed generation failed '
        '(${(result.stderr as String?)?.trim() ?? 'unknown error'}); '
        'plaintext fallback in effect. Install openssl or provide '
        'ZEN_TLS_CERT_PATH / ZEN_TLS_KEY_PATH.',
      );
      return null;
    }
    if (!await certFile.exists() || !await keyFile.exists()) return null;

    // Best-effort key permission hardening.
    try {
      await Process.run('chmod', ['600', keyFile.path]);
    } catch (_) {}

    final material = await _load(
      certPath: certFile.path,
      keyPath: keyFile.path,
      userProvided: false,
    );
    if (material == null) {
      stderr.writeln('TLS: generated certificate failed to load.');
    }
    return material;
  }
}
