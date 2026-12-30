import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../../core/security/approval_center.dart';

/// Root-level host that turns [ApprovalCenter] queue entries into modal
/// approval dialogs. Mounted above the Navigator via `MaterialApp.builder`
/// + `navigatorKey`, so the popup appears over ANY screen — settings,
/// voice, chat — without the user navigating anywhere.
class ApprovalGateHost extends StatefulWidget {
  final ApprovalCenter center;
  final GlobalKey<NavigatorState> navigatorKey;
  final Widget? child;

  const ApprovalGateHost({
    super.key,
    required this.center,
    required this.navigatorKey,
    this.child,
  });

  @override
  State<ApprovalGateHost> createState() => _ApprovalGateHostState();
}

class _ApprovalGateHostState extends State<ApprovalGateHost> {
  bool _dialogOpen = false;

  @override
  void initState() {
    super.initState();
    widget.center.addListener(_maybePresent);
    // The queue may already hold items before the first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybePresent());
  }

  @override
  void didUpdateWidget(ApprovalGateHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.center != widget.center) {
      oldWidget.center.removeListener(_maybePresent);
      widget.center.addListener(_maybePresent);
    }
  }

  @override
  void dispose() {
    widget.center.removeListener(_maybePresent);
    super.dispose();
  }

  void _maybePresent() {
    if (_dialogOpen || !mounted) return;
    if (widget.center.pending.isEmpty) return;
    final ctx = widget.navigatorKey.currentContext;
    if (ctx == null) return;
    _dialogOpen = true;
    showDialog<void>(
      context: ctx,
      barrierDismissible: false,
      builder: (_) => ApprovalRequestDialog(
        center: widget.center,
        item: widget.center.pending.first,
      ),
    ).whenComplete(() {
      _dialogOpen = false;
      // A queued request may remain — surface the next one.
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybePresent());
    });
  }

  @override
  Widget build(BuildContext context) => widget.child ?? const SizedBox.shrink();
}

/// Modal approval popup for a single pending request.
class ApprovalRequestDialog extends StatefulWidget {
  final ApprovalCenter center;

  /// The approval this dialog is deciding — captured at presentation
  /// time so a polling refresh cannot swap the item mid-decision.
  final Map<String, dynamic> item;

  const ApprovalRequestDialog({
    super.key,
    required this.center,
    required this.item,
  });

  @override
  State<ApprovalRequestDialog> createState() => _ApprovalRequestDialogState();
}

class _ApprovalRequestDialogState extends State<ApprovalRequestDialog> {
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    // If the request disappears underneath us (remote timeout, resolved
    // on another device, poll refresh), close the dialog.
    widget.center.addListener(_onCenterChanged);
  }

  @override
  void dispose() {
    widget.center.removeListener(_onCenterChanged);
    super.dispose();
  }

  void _onCenterChanged() {
    if (!mounted || _busy) return;
    final id = ApprovalCenter.idOf(widget.item);
    final stillPending = widget.center.pending.any(
      (e) => ApprovalCenter.idOf(e) == id,
    );
    if (!stillPending) Navigator.of(context).maybePop();
  }

  Map<String, dynamic> get _item => widget.item;

  bool get _itemStillPending => widget.center.pending.any(
        (e) => ApprovalCenter.idOf(e) == ApprovalCenter.idOf(widget.item),
      );

  Future<void> _decide(bool approved) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final outcome = await widget.center.resolve(_item, approved);
    if (!mounted) return;
    // The decision may have removed the item (resolved) or it may have
    // vanished mid-flight (remote timeout / resolved elsewhere).
    if (!_itemStillPending) {
      Navigator.of(context).maybePop();
      return;
    }
    setState(() => _busy = false);
    switch (outcome) {
      case ApprovalOutcome.resolved:
        // Item removed but still reported pending — defensive pop.
        Navigator.of(context).maybePop();
      case ApprovalOutcome.stepUpFailed:
        setState(() {
          _error =
              'Identity verification was cancelled or failed — the request '
              'was NOT approved.';
        });
      case ApprovalOutcome.failed:
        setState(() {
          _error =
              'Could not deliver the decision — check the connection and '
              'retry.';
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final item = _item;
    final tool = ApprovalCenter.toolNameOf(item);
    final sensitive = ApprovalCenter.requiresStepUp(item);
    final extra = widget.center.pending.length - 1;
    final source = item['requested_by']?.toString() ?? 'remote device';

    Uint8List? thumbBytes;
    final rawThumb = item['thumbnail_base64'];
    if (rawThumb is String && rawThumb.isNotEmpty) {
      try {
        thumbBytes = base64Decode(rawThumb);
      } catch (_) {}
    }

    final argsPreview = _argsPreview(item['args']);

    // Back/outside-tap dismissal is allowed but the host immediately
    // re-presents while the request is still pending — an approval
    // cannot be silently dismissed; it must be approved or denied
    // (or expire on the bridge side).
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    sensitive
                        ? Icons.verified_user_rounded
                        : Icons.devices_other_rounded,
                    color: sensitive ? scheme.error : scheme.primary,
                    size: 22,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      extra > 0
                          ? 'Approval required (+$extra more)'
                          : 'Approval required',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                'Requested by $source',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (thumbBytes != null)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.memory(
                        thumbBytes,
                        width: 56,
                        height: 56,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                      ),
                    ),
                  if (thumbBytes != null) const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tool,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (argsPreview != null) ...[
                          const SizedBox(height: 6),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHighest
                                  .withValues(alpha: 0.5),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              argsPreview,
                              maxLines: 6,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontFamily: 'monospace',
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              if (sensitive) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(
                      Icons.fingerprint_rounded,
                      size: 14,
                      color: scheme.error,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Sensitive action — biometric or device PIN '
                        'verification required to approve',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.error,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.error,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _busy ? null : () => _decide(false),
                    child: const Text('Deny'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _busy ? null : () => _decide(true),
                    icon: _busy
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child:
                                CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            sensitive
                                ? Icons.lock_outline_rounded
                                : Icons.check_rounded,
                            size: 16,
                          ),
                    label: Text(_busy ? 'Working…' : 'Approve'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String? _argsPreview(Object? args) {
    if (args == null) return null;
    String text;
    if (args is Map || args is List) {
      try {
        text = const JsonEncoder.withIndent('  ').convert(args);
      } catch (_) {
        text = args.toString();
      }
    } else {
      text = args.toString();
    }
    text = text.trim();
    if (text.isEmpty || text == '{}' || text == '[]') return null;
    const max = 800;
    return text.length > max ? '${text.substring(0, max)}…' : text;
  }
}
