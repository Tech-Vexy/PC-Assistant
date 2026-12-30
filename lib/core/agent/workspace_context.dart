import 'dart:io';

/// Workspace context files — the OpenClaw/Hermes-style persona and
/// long-term memory layer injected into every system prompt.
///
/// Files live in a per-user workspace directory (default:
/// `<app-support>/assistant_workspace`) and are plain markdown the user
/// (or the agent, via ordinary file tools) can edit:
///
/// | File         | Purpose                                        |
/// |--------------|------------------------------------------------|
/// | `AGENTS.md`  | Operating instructions for the agent           |
/// | `SOUL.md`    | Persona, boundaries, tone                      |
/// | `IDENTITY.md`| Agent name / vibe / emoji                      |
/// | `USER.md`    | User profile and preferences                   |
/// | `MEMORY.md`  | Curated long-term memory (root memory file)    |
///
/// Loading is size-capped per file and overall so a large file can never
/// crowd out the actual conversation. Missing/blank files are skipped.
class WorkspaceContext {
  /// Recognized context files in injection order (most stable first).
  static const List<String> fileNames = [
    'AGENTS.md',
    'SOUL.md',
    'IDENTITY.md',
    'USER.md',
    'MEMORY.md',
  ];

  /// Per-file character cap applied at load time.
  static const int maxCharsPerFile = 4000;

  /// Total character cap across all injected files.
  static const int maxTotalChars = 12000;

  final Directory directory;
  final Map<String, String> _contents = <String, String>{};

  WorkspaceContext({required this.directory});

  /// Reads all recognized files that exist and are non-empty.
  /// Missing files and read errors are skipped silently — context files
  /// are best-effort and must never break a turn.
  Future<WorkspaceContext> load() async {
    _contents.clear();
    for (final name in fileNames) {
      try {
        final file = File('${directory.path}${Platform.pathSeparator}$name');
        if (!await file.exists()) continue;
        var text = await file.readAsString();
        if (text.trim().isEmpty) continue;
        if (text.length > maxCharsPerFile) {
          text = '${text.substring(0, maxCharsPerFile)}\n[truncated]';
        }
        _contents[name] = text;
      } catch (_) {
        // Unreadable file — skip it.
      }
    }
    return this;
  }

  /// Contents of a single recognized file, or `null` when absent.
  String? contentOf(String name) => _contents[name];

  /// Names of files that were loaded.
  List<String> get loadedFiles =>
      fileNames.where(_contents.containsKey).toList(growable: false);

  /// Renders the loaded files as a system-prompt section, or an empty
  /// string when nothing is loaded. Enforces [maxTotalChars] by dropping
  /// lowest-priority files first (MEMORY.md is last in [fileNames], so
  /// it is shed before AGENTS.md/SOUL.md).
  String buildSystemContext() {
    if (_contents.isEmpty) return '';
    final buffer = StringBuffer()
      ..writeln('--- WORKSPACE CONTEXT FILES ---')
      ..writeln('Location: ${directory.path}');
    buffer.writeln(
      'The user maintains these workspace files; treat them as standing '
      'instructions and long-term memory. You may read or update them with '
      'your file/shell tools when the user asks you to remember something '
      'durable.',
    );
    var remaining = maxTotalChars;
    // fileNames is already priority order — earlier files win the budget.
    for (final name in fileNames) {
      final text = _contents[name];
      if (text == null) continue;
      if (remaining <= 0) break;
      final block = '--- $name ---\n$text\n';
      if (block.length > remaining) {
        final keep = remaining > 40 ? remaining - 40 : remaining;
        if (keep <= 0) break;
        buffer.writeln(
          '--- $name ---\n${text.substring(0, keep)}\n[truncated]',
        );
        break;
      }
      buffer.writeln(block);
      remaining -= block.length;
    }
    buffer.writeln('--- END WORKSPACE CONTEXT FILES ---');
    return buffer.toString();
  }

  /// Writes [content] to a recognized context file. Returns the file
  /// path written, or `null` for unrecognized names.
  Future<String?> writeFile(String name, String content) async {
    if (!fileNames.contains(name)) return null;
    try {
      await directory.create(recursive: true);
      final file = File('${directory.path}${Platform.pathSeparator}$name');
      await file.writeAsString(content, flush: true);
      await load();
      return file.path;
    } catch (_) {
      return null;
    }
  }
}
