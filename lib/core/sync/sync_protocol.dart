/// Wire-protocol helpers for the cross-device sync layers.
///
/// Sync layers ride on the existing `/ws/session` WebSocket as namespaced
/// message types: `sync.<layer>.<op>` (client→host requests/events) and
/// `sync.<layer>.result` (host→client request replies). Server-initiated
/// pushes use `sync.<layer>.<event>` with no `id`.
library;

/// Registry of sync layer ids, in display order. Both the daemon host and
/// companion clients agree on this catalog during `sync.hello` negotiation.
const List<String> kSyncLayerIds = <String>[
  'memory',
  'notifications',
  'clipboard',
  'files',
];

/// Human-facing metadata for Settings UI.
const Map<String, ({String title, String subtitle})> kSyncLayerCatalog = {
  'memory': (
    title: 'Memories & Workflows',
    subtitle: 'Sync assistant memories, keys, and routines across devices',
  ),
  'notifications': (
    title: 'Notifications',
    subtitle: 'Mirror device notifications to paired companions',
  ),
  'clipboard': (
    title: 'Clipboard',
    subtitle: 'Bidirectional text clipboard sync',
  ),
  'files': (
    title: 'File Access',
    subtitle: 'Browse, pull, and push files on the remote host',
  ),
};

/// Message type for a layer op/event, e.g. `sync.memory.state`.
String syncMessageType(String layer, String op) => 'sync.$layer.$op';

/// Parsed sync message type.
class SyncMessageType {
  final String layer;
  final String op;

  const SyncMessageType(this.layer, this.op);
}

/// Parses `sync.<layer>.<op>` message types. Returns `null` for non-sync
/// types and for the bare `sync.hello`/`sync.hello_ack` handshake messages
/// (handled by the session/host directly).
SyncMessageType? parseSyncMessageType(String type) {
  if (!type.startsWith('sync.')) return null;
  final parts = type.split('.');
  if (parts.length < 3) return null;
  return SyncMessageType(parts[1], parts.sublist(2).join('.'));
}
