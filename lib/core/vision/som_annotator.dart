/// Set-of-Mark (SoM) visual grounding model and structural hierarchy hashing
/// for canvas, Flutter, WebView, and unlabeled native UI elements.
class SomMark {
  final int markId;
  final double centerX;
  final double centerY;
  final int left;
  final int top;
  final int right;
  final int bottom;
  final String className;
  final String? text;
  final String? contentDescription;
  final String? viewId;
  final bool unlabeled;

  const SomMark({
    required this.markId,
    required this.centerX,
    required this.centerY,
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    this.className = '',
    this.text,
    this.contentDescription,
    this.viewId,
    this.unlabeled = true,
  });

  factory SomMark.fromMap(Map<String, dynamic> map) {
    final rawBounds = map['bounds'];
    final bounds = rawBounds is Map
        ? Map<String, dynamic>.from(rawBounds)
        : const <String, dynamic>{};
    final left = (bounds['left'] as num?)?.toInt() ?? 0;
    final top = (bounds['top'] as num?)?.toInt() ?? 0;
    final right = (bounds['right'] as num?)?.toInt() ?? 0;
    final bottom = (bounds['bottom'] as num?)?.toInt() ?? 0;
    final cx = (map['x'] as num?)?.toDouble() ?? ((left + right) / 2.0);
    final cy = (map['y'] as num?)?.toDouble() ?? ((top + bottom) / 2.0);

    return SomMark(
      markId: (map['mark_id'] as num?)?.toInt() ??
          (map['markId'] as num?)?.toInt() ??
          0,
      centerX: cx,
      centerY: cy,
      left: left,
      top: top,
      right: right,
      bottom: bottom,
      className: map['className']?.toString() ?? '',
      text: map['text']?.toString(),
      contentDescription: map['contentDescription']?.toString(),
      viewId: map['id']?.toString(),
      unlabeled: map['unlabeled'] as bool? ?? true,
    );
  }

  Map<String, dynamic> toJson() => {
        'mark_id': markId,
        'x': centerX.round(),
        'y': centerY.round(),
        'unlabeled': unlabeled,
        'className': className,
        'bounds': {
          'left': left,
          'top': top,
          'right': right,
          'bottom': bottom,
        },
        if (text != null && text!.isNotEmpty) 'text': text,
        if (contentDescription != null && contentDescription!.isNotEmpty)
          'contentDescription': contentDescription,
        if (viewId != null && viewId!.isNotEmpty) 'id': viewId,
      };
}

/// Annotates interactive window nodes with numbered Set-of-Mark (`#1..#N`)
/// anchors and computes structural UI hashes for post-action verification.
class SetOfMarkAnnotator {
  const SetOfMarkAnnotator();

  /// Assigns numbered [SomMark] anchors to interactive UI nodes that lack
  /// semantic labels (or all interactive nodes when [annotateAllInteractive]
  /// is true). Password fields are always excluded.
  List<SomMark> extractMarksFromHierarchy(
    List<Map<String, dynamic>> nodes, {
    bool annotateAllInteractive = false,
    int maxMarks = 60,
  }) {
    final marks = <SomMark>[];
    final seenBounds = <String>{};
    var nextId = 1;

    for (final node in nodes) {
      if (nextId > maxMarks) break;
      if (node['isPassword'] == true) continue;

      final clickable = node['clickable'] == true ||
          node['editable'] == true ||
          node['checkable'] == true;
      if (!clickable) continue;

      final rawBounds = node['bounds'];
      if (rawBounds is! Map) continue;
      final b = Map<String, dynamic>.from(rawBounds);
      final left = (b['left'] as num?)?.toInt() ?? 0;
      final top = (b['top'] as num?)?.toInt() ?? 0;
      final right = (b['right'] as num?)?.toInt() ?? 0;
      final bottom = (b['bottom'] as num?)?.toInt() ?? 0;
      if ((right - left) < 16 ||
          (bottom - top) < 16 ||
          right <= 0 ||
          bottom <= 0) {
        continue;
      }

      final text = node['text']?.toString().trim() ?? '';
      final desc = node['contentDescription']?.toString().trim() ?? '';
      final unlabeled = text.isEmpty && desc.isEmpty;
      if (!annotateAllInteractive && !unlabeled) continue;

      final key = '$left,$top,$right,$bottom';
      if (!seenBounds.add(key)) continue;

      marks.add(
        SomMark(
          markId: nextId++,
          centerX: (left + right) / 2.0,
          centerY: (top + bottom) / 2.0,
          left: left,
          top: top,
          right: right,
          bottom: bottom,
          className: node['className']?.toString() ?? '',
          text: text.isEmpty ? null : text,
          contentDescription: desc.isEmpty ? null : desc,
          viewId: node['id']?.toString(),
          unlabeled: unlabeled,
        ),
      );
    }

    return marks;
  }

  /// Resolves a numbered `#markId` to physical tap coordinates `(x, y)`.
  ({double x, double y})? resolveMarkCoordinates(
    List<SomMark> marks,
    int markId,
  ) {
    for (final m in marks) {
      if (m.markId == markId) {
        return (x: m.centerX, y: m.centerY);
      }
    }
    return null;
  }

  /// Computes a deterministic structural hash of [nodes] so `ToolDispatcher`
  /// can verify that a tap, scroll, or text entry changed the screen state.
  static String computeHierarchyHash(List<Map<String, dynamic>> nodes) {
    var hash = 17;
    for (final n in nodes) {
      hash = (31 * hash + (n['className']?.toString().hashCode ?? 0)) &
          0x7fffffff;
      hash = (31 * hash + (n['text']?.toString().hashCode ?? 0)) & 0x7fffffff;
      hash =
          (31 * hash + (n['contentDescription']?.toString().hashCode ?? 0)) &
              0x7fffffff;
      final b = n['bounds'];
      if (b is Map) {
        final key = '${b['left']},${b['top']},${b['right']},${b['bottom']}';
        hash = (31 * hash + key.hashCode) & 0x7fffffff;
      }
    }
    return '${nodes.length}:${hash.toRadixString(16)}';
  }
}
