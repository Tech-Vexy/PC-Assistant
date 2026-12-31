import 'package:material_ui/material_ui.dart';

/// Lightweight markdown renderer for assistant chat bubbles.
///
/// Supports the subset LLM replies actually use: `**bold**`, `*italic*`,
/// `` `inline code` ``, fenced ``` code blocks ```, `#` headings, and
/// `-`/`*`/`1.` lists (one nesting level). Anything unrecognized renders
/// as plain text — no external dependency required.
class MarkdownText extends StatelessWidget {
  final String data;
  final TextStyle? style;

  const MarkdownText({super.key, required this.data, this.style});

  @override
  Widget build(BuildContext context) {
    final baseStyle =
        style ??
        TextStyle(
          fontSize: 14.5,
          height: 1.42,
          color: Theme.of(context).colorScheme.onSurface,
        );
    final blocks = _parseBlocks(data);
    if (blocks.length == 1 && blocks.first is String) {
      return SelectableText.rich(
        TextSpan(children: _inlineSpans(blocks.first as String, baseStyle)),
        style: baseStyle,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final block in blocks) _buildBlock(context, block, baseStyle),
      ],
    );
  }

  Widget _buildBlock(BuildContext context, Object block, TextStyle baseStyle) {
    final scheme = Theme.of(context).colorScheme;
    if (block is _CodeBlock) {
      return Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: SelectableText(
          block.text,
          style: baseStyle.copyWith(
            fontFamily: 'monospace',
            fontSize: 12,
            height: 1.35,
          ),
        ),
      );
    }
    if (block is _Heading) {
      return Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 2),
        child: SelectableText.rich(
          TextSpan(children: _inlineSpans(block.text, baseStyle)),
          style: baseStyle.copyWith(
            fontWeight: FontWeight.w700,
            fontSize: baseStyle.fontSize != null
                ? baseStyle.fontSize! + (block.level <= 2 ? 1.5 : 0.5)
                : null,
          ),
        ),
      );
    }
    if (block is _ListItem) {
      final indent = block.depth * 16.0;
      final marker = block.ordered ? '${block.index}.' : '•';
      return Padding(
        padding: EdgeInsets.only(left: indent, bottom: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 18,
              child: Text(
                marker,
                style: baseStyle.copyWith(color: scheme.primary),
              ),
            ),
            Expanded(
              child: SelectableText.rich(
                TextSpan(children: _inlineSpans(block.text, baseStyle)),
                style: baseStyle,
              ),
            ),
          ],
        ),
      );
    }
    if (block is _Rule) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Divider(color: scheme.outlineVariant.withValues(alpha: 0.5)),
      );
    }
    // Paragraph
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: SelectableText.rich(
        TextSpan(children: _inlineSpans(block as String, baseStyle)),
        style: baseStyle,
      ),
    );
  }

  /// Splits [data] into block-level units: code fences, headings, list
  /// items, and paragraphs (consecutive plain lines merged).
  List<Object> _parseBlocks(String data) {
    final lines = data.replaceAll('\r\n', '\n').split('\n');
    final blocks = <Object>[];
    final paragraph = StringBuffer();

    void flushParagraph() {
      final text = paragraph.toString().trimRight();
      paragraph.clear();
      if (text.trim().isNotEmpty) blocks.add(text.trim());
    }

    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trim();

      // Fenced code block
      if (trimmed.startsWith('```')) {
        flushParagraph();
        final lang = trimmed.substring(3).trim();
        final code = StringBuffer();
        i++;
        while (i < lines.length && !lines[i].trim().startsWith('```')) {
          code.writeln(lines[i]);
          i++;
        }
        i++; // consume closing fence (or run off the end)
        blocks.add(_CodeBlock(code.toString().trimRight(), lang));
        continue;
      }

      if (trimmed.isEmpty) {
        flushParagraph();
        i++;
        continue;
      }

      // Heading
      final heading = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(trimmed);
      if (heading != null) {
        flushParagraph();
        blocks.add(
          _Heading(heading.group(1)!.length, heading.group(2)!.trim()),
        );
        i++;
        continue;
      }

      // List item (unordered or ordered), with optional indent depth
      final list = RegExp(r'^(\s*)([-*•]|\d+[.)])\s+(.*)$').firstMatch(line);
      if (list != null) {
        flushParagraph();
        final marker = list.group(2)!;
        final ordered = RegExp(r'^\d').hasMatch(marker);
        final depth = (list.group(1)!.length / 2).floor().clamp(0, 3);
        blocks.add(
          _ListItem(
            text: list.group(3)!.trim(),
            ordered: ordered,
            index: ordered
                ? int.tryParse(marker.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0
                : 0,
            depth: depth,
          ),
        );
        i++;
        continue;
      }

      // Horizontal rule
      if (RegExp(r'^(-{3,}|\*{3,}|_{3,})\s*$').hasMatch(trimmed)) {
        flushParagraph();
        blocks.add(const _Rule());
        i++;
        continue;
      }

      // Plain paragraph line — merge consecutive lines with a space.
      if (paragraph.isNotEmpty) paragraph.write(' ');
      paragraph.write(trimmed);
      i++;
    }
    flushParagraph();
    return blocks;
  }

  /// Inline spans for `**bold**`, `*italic*`, and `` `code` ``.
  List<InlineSpan> _inlineSpans(String text, TextStyle base) {
    final spans = <InlineSpan>[];
    // `*italic*` is supported; `_italic_` is intentionally not — it
    // false-positives on snake_case identifiers common in code replies.
    final pattern = RegExp(r'(\*\*[^*]+\*\*|\*[^*\n]+\*|`[^`]+`)');
    var last = 0;
    for (final m in pattern.allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: text.substring(last, m.start)));
      }
      final token = m.group(0)!;
      if (token.startsWith('**')) {
        spans.add(
          TextSpan(
            text: token.substring(2, token.length - 2),
            style: base.copyWith(fontWeight: FontWeight.w700),
          ),
        );
      } else if (token.startsWith('`')) {
        spans.add(
          TextSpan(
            text: token.substring(1, token.length - 1),
            style: base.copyWith(
              fontFamily: 'monospace',
              fontSize: (base.fontSize ?? 14) * 0.88,
              backgroundColor: base.color?.withValues(alpha: 0.12),
            ),
          ),
        );
      } else {
        final inner = token.substring(1, token.length - 1);
        spans.add(
          TextSpan(
            text: inner,
            style: base.copyWith(fontStyle: FontStyle.italic),
          ),
        );
      }
      last = m.end;
    }
    if (last < text.length) {
      spans.add(TextSpan(text: text.substring(last)));
    }
    return spans.isEmpty ? [TextSpan(text: text)] : spans;
  }
}

class _CodeBlock {
  final String text;
  final String language;
  const _CodeBlock(this.text, this.language);
}

class _Heading {
  final int level;
  final String text;
  const _Heading(this.level, this.text);
}

class _ListItem {
  final String text;
  final bool ordered;
  final int index;
  final int depth;
  const _ListItem({
    required this.text,
    required this.ordered,
    required this.index,
    required this.depth,
  });
}

class _Rule {
  const _Rule();
}
