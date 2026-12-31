import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../security/key_vault.dart';
import '../sync_channel.dart';
import '../sync_layer_host.dart';
import '../sync_session.dart';

/// Signature for approval-gating destructive/mutating remote file ops.
typedef SyncApprovalRequester = Future<bool> Function(
  String tool,
  Map<String, dynamic> args,
);

/// Host side of the file sync layer: browse/pull/push/delete files on the
/// daemon host, restricted to [allowedRoots] (defaults to the user home).
///
/// Phone Link parity: read ops (`list`, `pull`) are ungated; mutating ops
/// (`push`, `delete`) go through [approvalRequester] when provided.
class FileSyncHostLayer extends HostSyncLayer {
  /// Directories remote clients may access. Paths are resolved and must
  /// stay inside one of these roots.
  final List<Directory> allowedRoots;

  /// Approval gate for `push`/`delete`. `null` → ops are denied.
  final SyncApprovalRequester? approvalRequester;

  /// Max bytes returned by a single `pull` (base64-encoded on the wire).
  final int maxPullBytes;
  final KeyVault? keyVault;

  FileSyncHostLayer({
    List<Directory>? allowedRoots,
    this.approvalRequester,
    this.keyVault,
    this.maxPullBytes = 8 * 1024 * 1024,
  }) : allowedRoots = allowedRoots ?? [_defaultHome()];

  static Directory _defaultHome() {
    final home = Platform.isWindows
        ? Platform.environment['USERPROFILE']
        : Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) return Directory(home);
    return Directory.current;
  }

  @override
  String get id => 'files';

  @override
  Future<bool> get enabled async =>
      await keyVault?.getSyncLayerEnabled(id) ?? false;

  @override
  Future<void> handle(
    SyncSocketChannel channel,
    String op,
    Map<String, dynamic> msg,
  ) async {
    switch (op) {
      case 'list':
        await _handleList(channel, msg);
        return;
      case 'pull':
        await _handlePull(channel, msg);
        return;
      case 'push':
        await _handlePush(channel, msg);
        return;
      case 'delete':
        await _handleDelete(channel, msg);
        return;
      case 'roots':
        channel.reply(
          'files',
          msg,
          data: {
            'roots': [for (final root in allowedRoots) root.path],
          },
        );
        return;
      default:
        channel.reply('files', msg, ok: false, error: 'Unknown file op: $op');
    }
  }

  /// Resolves [rawPath] (absolute or relative to the first root), follows
  /// symlinks on the target or nearest existing ancestor, and verifies the
  /// canonical path stays inside an allowed root. Returns `null` when denied.
  FileSystemEntity? _resolve(String? rawPath, {bool mustExist = false}) {
    if (allowedRoots.isEmpty) return null;
    final path = (rawPath == null || rawPath.trim().isEmpty)
        ? allowedRoots.first.path
        : rawPath.trim();
    final candidate = p.isAbsolute(path)
        ? path
        : p.join(allowedRoots.first.path, path);
    final normalized = p.normalize(p.absolute(candidate));
    final canonical = _canonicalizePath(normalized);
    if (canonical == null) return null;

    final inside = allowedRoots.any((root) {
      final rootAbs = p.normalize(p.absolute(root.path));
      final rootCanonical = _canonicalizePath(rootAbs) ?? rootAbs;
      return _isSameOrWithin(rootCanonical, canonical);
    });
    if (!inside) return null;
    if (!mustExist) {
      // Non-existent paths are fine for push targets.
      return File(canonical);
    }
    final type = FileSystemEntity.typeSync(canonical);
    if (type == FileSystemEntityType.notFound) return null;
    return type == FileSystemEntityType.file
        ? File(canonical)
        : Directory(canonical);
  }

  /// Resolves symlinks for [path]; when [path] does not yet exist, walks up
  /// to the nearest existing ancestor and re-appends the remaining segments.
  static String? _canonicalizePath(String path) {
    final pending = <String>[];
    var current = p.normalize(path);
    while (true) {
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        try {
          final resolved = File(current).resolveSymbolicLinksSync();
          if (pending.isEmpty) return p.normalize(resolved);
          return p.normalize(p.joinAll([resolved, ...pending.reversed]));
        } on FileSystemException {
          // Broken symlink or unreadable target — deny access.
          return null;
        }
      }
      final parent = p.dirname(current);
      if (parent == current) return p.normalize(path);
      pending.add(p.basename(current));
      current = parent;
    }
  }

  static bool _isSameOrWithin(String root, String target) {
    final caseInsensitive = Platform.isWindows || Platform.isMacOS;
    final normRoot = caseInsensitive ? root.toLowerCase() : root;
    final normTarget = caseInsensitive ? target.toLowerCase() : target;
    return p.equals(normRoot, normTarget) || p.isWithin(normRoot, normTarget);
  }

  Future<void> _handleList(
    SyncSocketChannel channel,
    Map<String, dynamic> msg,
  ) async {
    final entity = _resolve(msg['path']?.toString());
    final dir = entity is Directory ? entity : null;
    if (dir == null || !await dir.exists()) {
      channel.reply(
        'files',
        msg,
        ok: false,
        error: 'Directory not found or access denied',
      );
      return;
    }
    final entries = <Map<String, dynamic>>[];
    try {
      await for (final e in dir.list(followLinks: false)) {
        if (entries.length >= 500) break;
        final stat = await e.stat();
        entries.add({
          'name': e.uri.pathSegments.isEmpty ? e.path : e.uri.pathSegments.last,
          'path': e.path,
          'type': e is Directory ? 'dir' : 'file',
          'size': stat.size,
          'modified': stat.modified.millisecondsSinceEpoch,
        });
      }
    } catch (e) {
      channel.reply('files', msg, ok: false, error: e.toString());
      return;
    }
    entries.sort(
      (a, b) =>
          (a['type'] == 'dir' ? 0 : 1).compareTo(b['type'] == 'dir' ? 0 : 1),
    );
    channel.reply('files', msg, data: {'entries': entries});
  }

  Future<void> _handlePull(
    SyncSocketChannel channel,
    Map<String, dynamic> msg,
  ) async {
    final entity = _resolve(msg['path']?.toString(), mustExist: true);
    if (entity is! File) {
      channel.reply(
        'files',
        msg,
        ok: false,
        error: 'File not found or access denied',
      );
      return;
    }
    try {
      final stat = await entity.stat();
      if (stat.size > maxPullBytes) {
        channel.reply(
          'files',
          msg,
          ok: false,
          error: 'File too large (${stat.size} bytes > $maxPullBytes)',
        );
        return;
      }
      final bytes = await entity.readAsBytes();
      channel.reply(
        'files',
        msg,
        data: {
          'name': entity.uri.pathSegments.last,
          'path': entity.path,
          'size': bytes.length,
          'data': base64Encode(bytes),
        },
      );
    } catch (e) {
      channel.reply('files', msg, ok: false, error: e.toString());
    }
  }

  Future<void> _handlePush(
    SyncSocketChannel channel,
    Map<String, dynamic> msg,
  ) async {
    final approver = approvalRequester;
    if (approver == null) {
      channel.reply(
        'files',
        msg,
        ok: false,
        error: 'File push is not permitted on this host',
      );
      return;
    }
    final rawPath = msg['path']?.toString() ?? '';
    final data = msg['data']?.toString() ?? '';
    if (rawPath.isEmpty || data.isEmpty) {
      channel.reply(
        'files',
        msg,
        ok: false,
        error: 'path and data are required',
      );
      return;
    }
    final approved = await approver('sync_file_push', {
      'path': rawPath,
      'size': data.length,
    });
    if (!approved) {
      channel.reply(
        'files',
        msg,
        ok: false,
        error: 'Push denied or approval timed out',
      );
      return;
    }
    final target = _resolve(rawPath);
    if (target is! File) {
      channel.reply('files', msg, ok: false, error: 'Invalid push target');
      return;
    }
    try {
      final bytes = base64Decode(data);
      await target.parent.create(recursive: true);
      await target.writeAsBytes(bytes, flush: true);
      channel.reply(
        'files',
        msg,
        data: {'status': 'done', 'path': target.path, 'size': bytes.length},
      );
    } catch (e) {
      channel.reply('files', msg, ok: false, error: e.toString());
    }
  }

  Future<void> _handleDelete(
    SyncSocketChannel channel,
    Map<String, dynamic> msg,
  ) async {
    final approver = approvalRequester;
    if (approver == null) {
      channel.reply(
        'files',
        msg,
        ok: false,
        error: 'File delete is not permitted on this host',
      );
      return;
    }
    final rawPath = msg['path']?.toString() ?? '';
    if (rawPath.isEmpty) {
      channel.reply('files', msg, ok: false, error: 'path is required');
      return;
    }
    final approved = await approver('sync_file_delete', {'path': rawPath});
    if (!approved) {
      channel.reply(
        'files',
        msg,
        ok: false,
        error: 'Delete denied or approval timed out',
      );
      return;
    }
    final entity = _resolve(rawPath, mustExist: true);
    try {
      if (entity is File) {
        await entity.delete();
      } else if (entity is Directory) {
        await entity.delete(recursive: false);
      } else {
        channel.reply('files', msg, ok: false, error: 'Path not found');
        return;
      }
      channel.reply('files', msg, data: {'status': 'done'});
    } catch (e) {
      channel.reply('files', msg, ok: false, error: e.toString());
    }
  }
}

/// Client side helpers for the file sync layer.
class FileSyncClientLayer extends SyncLayer {
  final KeyVault? keyVault;
  SyncChannel? _channel;

  FileSyncClientLayer({this.keyVault});

  @override
  String get id => 'files';

  @override
  String get displayName => 'File Access';

  @override
  Future<bool> get enabled async {
    final vault = keyVault;
    if (vault == null) return false;
    // File access is opt-in: default off.
    return await vault.getSyncLayerEnabled(id) ?? false;
  }

  @override
  Future<void> onActivated(SyncChannel channel) async {
    _channel = channel;
  }

  @override
  Future<void> onDeactivated(SyncChannel channel) async {
    _channel = null;
  }

  /// Lists [path] on the host (empty/null → first allowed root).
  Future<List<Map<String, dynamic>>> list({String? path}) async {
    final channel = _channel;
    if (channel == null) return const [];
    final res = await channel.request('files', 'list', {'path': ?path});
    final entries = res['entries'];
    if (entries is! List) return const [];
    return entries
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();
  }

  /// Downloads a host file; returns its bytes or `null` on failure.
  Future<Uint8List?> pull(String remotePath) async {
    final channel = _channel;
    if (channel == null) return null;
    try {
      final res = await channel.request('files', 'pull', {
        'path': remotePath,
      }, const Duration(seconds: 120));
      final data = res['data']?.toString();
      if (data == null || data.isEmpty) return null;
      return Uint8List.fromList(base64Decode(data));
    } catch (_) {
      return null;
    }
  }

  /// Writes [bytes] to [remotePath] on the host (approval-gated there).
  Future<bool> push(String remotePath, List<int> bytes) async {
    final channel = _channel;
    if (channel == null || bytes.isEmpty) return false;
    try {
      await channel.request('files', 'push', {
        'path': remotePath,
        'data': base64Encode(bytes),
      }, const Duration(seconds: 120));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Deletes [remotePath] on the host (approval-gated there).
  Future<bool> delete(String remotePath) async {
    final channel = _channel;
    if (channel == null) return false;
    try {
      await channel.request('files', 'delete', {'path': remotePath});
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Convenience: pull a remote file into a local [File].
  Future<bool> pullToFile(String remotePath, File localFile) async {
    final bytes = await pull(remotePath);
    if (bytes == null) return false;
    try {
      await localFile.parent.create(recursive: true);
      await localFile.writeAsBytes(bytes, flush: true);
      return true;
    } catch (_) {
      return false;
    }
  }
}
