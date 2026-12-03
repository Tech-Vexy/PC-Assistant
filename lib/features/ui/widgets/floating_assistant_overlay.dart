import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../theme/zen_theme.dart';
import 'glass_container.dart';

/// Floating glassmorphic overlay pill providing ambient visual feedback when
/// the assistant is actively listening or speaking.
class FloatingAssistantOverlay extends StatelessWidget {
  final bool isListening;
  final bool isSpeaking;
  final String transcript;
  final VoidCallback onDismiss;

  const FloatingAssistantOverlay({
    super.key,
    required this.isListening,
    required this.isSpeaking,
    required this.transcript,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    if (!isListening && !isSpeaking && transcript.isEmpty) {
      return const SizedBox.shrink();
    }

    final scheme = Theme.of(context).colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final isCupertino = ZenAdaptive.isCupertino(context);

    final accentColor = isListening
        ? (isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0D9488))
        : isSpeaking
            ? (isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706))
            : scheme.primary;

    return Positioned(
      top: 48,
      left: 16,
      right: 16,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: Material(
            color: Colors.transparent,
            child: GlassContainer(
              blur: 20,
              opacity: 0.12,
              borderRadius: BorderRadius.circular(28),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              border: Border.all(
                color: accentColor.withValues(alpha: 0.45),
                width: 1.2,
              ),
              child: Row(
                children: [
                  AnimatedVoiceVisualizer(
                    isActive: isListening || isSpeaking,
                    color: accentColor,
                    height: 18,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      transcript.isNotEmpty
                          ? transcript
                          : isListening
                              ? 'Listening...'
                              : isSpeaking
                                  ? 'Speaking...'
                                  : 'Ready',
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: Icon(
                      isCupertino
                          ? CupertinoIcons.xmark
                          : Icons.close_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                    onPressed: onDismiss,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
