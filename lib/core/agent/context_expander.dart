import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Result of expanding `@`-references in a user prompt.
class ContextExpansion {
  /// The prompt with successfully resolved references inlined.
  final String text;

  /// Human-readable notes about what was expanded or skipped — surfaced
  /// in logs/journal, never shown as chat content.
  final List<String> notes;

  const ContextExpansion({required this.text, required this.notes});
}

/// Expands Hermes-style `@` references in user prompts before inference:
///
/// - `@/abs/or/relative/path.ext` — inlines file contents (size-capped)
/// - `@https://…` / `@http://…` — fetches and inlines text content
///
/// Relative paths resolve against the workspace directory first, then the
/// process working directory. Only references the *user typed* are
/// expanded — this runs on inbound prompts, never on model output.
/// Failures leave the original token untouched and are recorded in
/// [ContextExpansion.notes].
class ContextExpander {
  /// Workspace directory relative paths resolve against first.
  final Directory? workspaceDir;

  /// Injectable fetcher for `@url` references (tests substitute a fake).
  final Future<String?> Function(Uri url) urlFetcher;

  final int maxRefs;
  final int maxFileChars;
  final int maxUrlChars;
  final Duration urlTimeout;

  static final RegExp _refPattern = RegExp(
    r'@(https?://[^\s@]+)|@([/~.A-Za-z0-9_\-][^\s@]*)',
  );

  /// Trailing punctuation that is almost never part of a file name or URL.
  static const String _trailingPunct = '.,;:!?)]}\'"';

  ContextExpander({
    this.workspaceDir,
    Future<String?> Function(Uri url)? urlFetcher,
    this.maxRefs = 5,
    this.maxFileChars = 12000,
    this.maxUrlChars = 8000,
    this.urlTimeout = const Duration(seconds: 10),
  }) : urlFetcher = urlFetcher ?? _defaultFetch;

  static Future<String?> _defaultFetch(Uri url) async {
    try {
      final response = await http
          .get(url, headers: {'Accept': 'text/*,application/json'})
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return null;
      final contentType = response.headers['content-type'] ?? '';
      final looksText = contentType.isEmpty ||
          contentType.startsWith('text/') ||
          contentType.contains('json') ||
          contentType.contains('xml') ||
          contentType.contains('javascript') ||
          contentType.contains('markdown');
      if (!looksText) return null;
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  /// Expands all resolvable `@` references in [input].
  Future<ContextExpansion> expand(String input) async {
    final notes = <String>[];
    if (!input.contains('@')) {
      return ContextExpansion(text: input, notes: notes);
    }

    final matches = _refPattern.allMatches(input).toList();
    if (matches.isEmpty) {
      return ContextExpansion(text: input, notes: notes);
    }

    // Replace from the end so earlier offsets stay valid.
    var text = input;
    var expanded = 0;
    final totalCap = maxFileChars * 2 + maxUrlChars;
    var injectedChars = 0;

    for (final m in matches.reversed) {
      if (expanded >= maxRefs) break;
      final url = m.group(1);
      final matchedRef = url ?? m.group(2) ?? '';
      var rawRef = matchedRef;
      while (rawRef.isNotEmpty &&
          _trailingPunct.contains(rawRef[rawRef.length - 1])) {
        rawRef = rawRef.substring(0, rawRef.length - 1);
      }
      if (rawRef.isEmpty) continue;
      // Trailing punctuation stripped above stays in the output — only
      // replace the span covering the actual reference.
      final effectiveEnd = m.end - (matchedRef.length - rawRef.length);

      String? block;
      String? note;
      if (url != null) {
        final result = await _expandUrl(rawRef, injectedChars, totalCap);
        block = result.block;
        note = result.note;
      } else {
        final result = await _expandFile(rawRef, injectedChars, totalCap);
        block = result.block;
        note = result.note;
      }
      if (note != null) notes.add(note);
      if (block == null) continue;

      injectedChars += block.length;
      expanded++;
      text = text.replaceRange(m.start, effectiveEnd, block);
    }

    return ContextExpansion(text: text, notes: notes);
  }

  Future<({String? block, String? note})> _expandFile(
    String ref,
    int injectedChars,
    int totalCap,
  ) async {
    final candidates = <File>[
      if (ref.startsWith('/') || ref.startsWith('~') || ref.contains(':'))
        File(ref.replaceFirst('~', Platform.environment['HOME'] ?? '~')),
      if (workspaceDir != null)
        File('${workspaceDir!.path}${Platform.pathSeparator}$ref'),
      File(ref),
    ];
    File? target;
    for (final candidate in candidates) {
      try {
        if (await candidate.exists() &&
            await FileSystemEntity.type(candidate.path, followLinks: false) ==
                FileSystemEntityType.file) {
          target = candidate;
          break;
        }
      } catch (_) {}
    }
    if (target == null) {
      return (block: null, note: '@$ref: not found — left as text');
    }
    try {
      final stat = await target.stat();
      if (stat.size > maxFileChars * 4) {
        return (
          block: null,
          note: '@$ref: too large (${stat.size} bytes) — left as text',
        );
      }
      var content = await target.readAsString();
      var truncated = false;
      if (content.length > maxFileChars) {
        content = content.substring(0, maxFileChars);
        truncated = true;
      }
      final budget = totalCap - injectedChars;
      if (content.length > budget && budget > 0) {
        content = content.substring(0, budget);
        truncated = true;
      }
      final block = StringBuffer()
        ..writeln('--- @file: ${target.path} ---')
        ..writeln(content)
        ..write('--- end @file ---');
      if (truncated) block.write(' (truncated)');
      return (
        block: block.toString(),
        note: '@$ref: inlined ${target.path}',
      );
    } catch (_) {
      return (block: null, note: '@$ref: unreadable — left as text');
    }
  }

  Future<({String? block, String? note})> _expandUrl(
    String rawUrl,
    int injectedChars,
    int totalCap,
  ) async {
    final Uri uri;
    try {
      uri = Uri.parse(rawUrl);
    } catch (_) {
      return (block: null, note: '@$rawUrl: invalid URL — left as text');
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return (block: null, note: '@$rawUrl: unsupported scheme — left as text');
    }
    String? fetched;
    try {
      fetched = await urlFetcher(uri).timeout(urlTimeout);
    } catch (_) {
      fetched = null;
    }
    if (fetched == null || fetched.trim().isEmpty) {
      return (block: null, note: '@$rawUrl: fetch failed — left as text');
    }
    var content = fetched;
    var truncated = false;
    if (content.length > maxUrlChars) {
      content = content.substring(0, maxUrlChars);
      truncated = true;
    }
    final budget = totalCap - injectedChars;
    if (content.length > budget && budget > 0) {
      content = content.substring(0, budget);
      truncated = true;
    }
    final block = StringBuffer()
      ..writeln('--- @url: $rawUrl ---')
      ..writeln(content)
      ..write('--- end @url ---');
    if (truncated) block.write(' (truncated)');
    return (block: block.toString(), note: '@$rawUrl: fetched and inlined');
  }
}
