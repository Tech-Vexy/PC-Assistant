import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../theme/zen_theme.dart';

/// Descriptor for a single segment in [AdaptiveSegmentedControl].
class AdaptiveSegment<T extends Object> {
  final T value;
  final String label;
  final IconData? icon;

  const AdaptiveSegment({
    required this.value,
    required this.label,
    this.icon,
  });
}

/// Renders a `CupertinoSlidingSegmentedControl` on macOS/iOS and a Material 3
/// `SegmentedButton` on Android/Linux/Windows.
class AdaptiveSegmentedControl<T extends Object> extends StatelessWidget {
  final List<AdaptiveSegment<T>> segments;
  final T selected;
  final ValueChanged<T> onChanged;

  const AdaptiveSegmentedControl({
    super.key,
    required this.segments,
    required this.selected,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;

    if (isCupertino) {
      final children = <T, Widget>{
        for (final seg in segments)
          seg.value: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (seg.icon != null) ...[
                  Icon(seg.icon, size: 14),
                  const SizedBox(width: 5),
                ],
                Flexible(
                  child: Text(
                    seg.label,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
      };

      return SizedBox(
        width: double.infinity,
        child: CupertinoSlidingSegmentedControl<T>(
          groupValue: selected,
          children: children,
          onValueChanged: (val) {
            if (val != null && val != selected) {
              HapticFeedback.selectionClick();
              onChanged(val);
            }
          },
        ),
      );
    }

    return SizedBox(
      width: double.infinity,
      child: SegmentedButton<T>(
        showSelectedIcon: false,
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          ),
          side: WidgetStatePropertyAll(
            BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.7)),
          ),
        ),
        segments: [
          for (final seg in segments)
            ButtonSegment<T>(
              value: seg.value,
              icon: seg.icon != null ? Icon(seg.icon, size: 16) : null,
              label: Text(
                seg.label,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
        selected: {selected},
        onSelectionChanged: (values) {
          final next = values.first;
          if (next != selected) {
            HapticFeedback.selectionClick();
            onChanged(next);
          }
        },
      ),
    );
  }
}

/// Renders `CupertinoSearchTextField` on Apple platforms and Material 3
/// `SearchBar` on Android, Linux, and Windows.
class AdaptiveSearchBar extends StatelessWidget {
  final TextEditingController controller;
  final String placeholder;
  final ValueChanged<String>? onChanged;

  const AdaptiveSearchBar({
    super.key,
    required this.controller,
    required this.placeholder,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    if (ZenAdaptive.isCupertino(context)) {
      return CupertinoSearchTextField(
        controller: controller,
        placeholder: placeholder,
        onChanged: onChanged,
      );
    }

    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        return SearchBar(
          controller: controller,
          hintText: placeholder,
          onChanged: onChanged,
          constraints: const BoxConstraints(minHeight: 42, maxHeight: 42),
          elevation: const WidgetStatePropertyAll(0),
          backgroundColor: WidgetStatePropertyAll(
            scheme.surfaceContainerHigh.withValues(alpha: 0.75),
          ),
          side: WidgetStatePropertyAll(
            BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
          ),
          leading: Icon(
            Icons.search_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          trailing: value.text.isNotEmpty
              ? [
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      controller.clear();
                      onChanged?.call('');
                    },
                  ),
                ]
              : null,
        );
      },
    );
  }
}

/// Inset-grouped section header + surface card matching Material 3 Expressive
/// and Cupertino inset-grouped list styling.
class AdaptiveSection extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Color? accentColor;
  final Widget child;
  final EdgeInsetsGeometry padding;

  const AdaptiveSection({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.accentColor,
    required this.child,
    this.padding = const EdgeInsets.all(16),
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isCupertino = ZenAdaptive.isCupertino(context);
    final effectiveAccent = accentColor ?? scheme.primary;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: effectiveAccent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 18, color: effectiveAccent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: accentColor ?? scheme.onSurface,
                      ),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontSize: 11.5,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Container(
          width: double.infinity,
          padding: padding,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(isCupertino ? 14 : 20),
            border: Border.all(
              color: (accentColor ?? scheme.outlineVariant).withValues(
                alpha: accentColor != null ? 0.35 : 0.5,
              ),
            ),
          ),
          child: child,
        ),
      ],
    );
  }
}

/// Platform-adaptive navigation routes, desktop modal sheets, and dialogs.
class AdaptiveNavigation {
  AdaptiveNavigation._();

  /// Opens [child] as a centered modal sheet on wide desktop windows, a
  /// `CupertinoPageRoute` on macOS/iOS, or a Material 3 route on Android/Linux.
  static Future<T?> openScreenOrSheet<T>(
    BuildContext context, {
    required Widget child,
    String? title,
  }) {
    if (ZenAdaptive.isWide(context)) {
      final scheme = Theme.of(context).colorScheme;
      return showDialog<T>(
        context: context,
        barrierColor: Colors.black.withValues(alpha: 0.45),
        builder: (ctx) => Dialog(
          backgroundColor: scheme.surface,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 32,
            vertical: 28,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(26),
            side: BorderSide(
              color: scheme.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720, maxHeight: 740),
            child: child,
          ),
        ),
      );
    }

    if (ZenAdaptive.isCupertino(context)) {
      return Navigator.push<T>(
        context,
        CupertinoPageRoute<T>(
          title: title,
          builder: (_) => child,
        ),
      );
    }

    return Navigator.push<T>(
      context,
      MaterialPageRoute<T>(builder: (_) => child),
    );
  }

  /// Displays a native `CupertinoAlertDialog` on Apple platforms and a
  /// Material 3 `AlertDialog` elsewhere.
  static Future<bool> confirmDialog(
    BuildContext context, {
    required String title,
    required String message,
    required String confirmLabel,
    String cancelLabel = 'Cancel',
    bool isDestructive = false,
  }) async {
    if (ZenAdaptive.isCupertino(context)) {
      final result = await showCupertinoDialog<bool>(
        context: context,
        builder: (ctx) => CupertinoAlertDialog(
          title: Text(title),
          content: Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(message),
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(cancelLabel),
            ),
            CupertinoDialogAction(
              isDestructiveAction: isDestructive,
              isDefaultAction: !isDestructive,
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(confirmLabel),
            ),
          ],
        ),
      );
      return result ?? false;
    }

    final scheme = Theme.of(context).colorScheme;
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(cancelLabel),
          ),
          FilledButton(
            style: isDestructive
                ? FilledButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  )
                : null,
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  /// Prompts the user for single-line text input using an OS-adaptive dialog.
  static Future<String?> promptTextDialog(
    BuildContext context, {
    required String title,
    required String message,
    required String hintText,
    required String confirmLabel,
    String cancelLabel = 'Cancel',
  }) async {
    final ctrl = TextEditingController();
    try {
      if (ZenAdaptive.isCupertino(context)) {
        return await showCupertinoDialog<String>(
          context: context,
          builder: (ctx) => CupertinoAlertDialog(
            title: Text(title),
            content: Column(
              children: [
                const SizedBox(height: 6),
                Text(message, style: const TextStyle(fontSize: 12.5)),
                const SizedBox(height: 12),
                CupertinoTextField(
                  controller: ctrl,
                  placeholder: hintText,
                  autofocus: true,
                ),
              ],
            ),
            actions: [
              CupertinoDialogAction(
                onPressed: () => Navigator.pop(ctx),
                child: Text(cancelLabel),
              ),
              CupertinoDialogAction(
                isDefaultAction: true,
                onPressed: () {
                  final text = ctrl.text.trim();
                  Navigator.pop(ctx, text.isEmpty ? null : text);
                },
                child: Text(confirmLabel),
              ),
            ],
          ),
        );
      }

      return await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                message,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                autofocus: true,
                decoration: InputDecoration(hintText: hintText),
                onSubmitted: (val) {
                  final text = val.trim();
                  Navigator.pop(ctx, text.isEmpty ? null : text);
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(cancelLabel),
            ),
            FilledButton(
              onPressed: () {
                final text = ctrl.text.trim();
                Navigator.pop(ctx, text.isEmpty ? null : text);
              },
              child: Text(confirmLabel),
            ),
          ],
        ),
      );
    } finally {
      ctrl.dispose();
    }
  }
}
