import 'dart:math' as math;
import 'dart:ui';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

/// Theme-adaptive glassmorphic / tonal surface container.
///
/// Automatically adjusts translucency, specular borders, and elevation shadows
/// for both Light and Dark system themes. Passing `blur: 0` bypasses
/// `BackdropFilter` for 120 Hz scroll performance inside list items.
class GlassContainer extends StatelessWidget {
  final Widget child;
  final double blur;
  final double opacity;
  final BorderRadius? borderRadius;
  final Border? border;
  final Color? color;
  final LinearGradient? gradient;
  final List<BoxShadow>? shadows;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double? width;
  final double? height;
  final Clip clipBehavior;

  const GlassContainer({
    super.key,
    required this.child,
    this.blur = 16.0,
    this.opacity = 0.08,
    this.borderRadius,
    this.border,
    this.color,
    this.gradient,
    this.shadows,
    this.padding,
    this.margin,
    this.width,
    this.height,
    this.clipBehavior = Clip.antiAlias,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final scheme = theme.colorScheme;
    final effectiveBorderRadius = borderRadius ?? BorderRadius.circular(18);

    final effectiveBorder =
        border ??
        Border.all(
          color: isDark
              ? Colors.white.withValues(alpha: 0.14)
              : scheme.outlineVariant.withValues(alpha: 0.55),
          width: 1.1,
        );

    final LinearGradient effectiveGradient;
    if (gradient != null) {
      effectiveGradient = gradient!;
    } else if (isDark) {
      final base = color ?? Colors.white;
      effectiveGradient = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          base.withValues(alpha: (opacity * 1.75).clamp(0.0, 0.95)),
          base.withValues(alpha: (opacity * 0.65).clamp(0.0, 0.95)),
        ],
      );
    } else {
      final tint = color;
      effectiveGradient = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: tint != null
            ? [
                Color.alphaBlend(
                  tint.withValues(alpha: (opacity * 1.35).clamp(0.06, 0.35)),
                  Colors.white.withValues(alpha: 0.84),
                ),
                Color.alphaBlend(
                  tint.withValues(alpha: (opacity * 0.8).clamp(0.04, 0.25)),
                  Colors.white.withValues(alpha: 0.72),
                ),
              ]
            : [
                Colors.white.withValues(alpha: 0.84),
                Colors.white.withValues(alpha: 0.68),
              ],
      );
    }

    final defaultShadows = isDark
        ? [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.24),
              blurRadius: 18,
              offset: const Offset(0, 8),
            ),
          ]
        : [
            BoxShadow(
              color: scheme.primary.withValues(alpha: 0.06),
              blurRadius: 20,
              offset: const Offset(0, 8),
            ),
          ];

    Widget content = Container(
      width: width,
      height: height,
      padding: padding,
      decoration: BoxDecoration(
        borderRadius: effectiveBorderRadius,
        border: effectiveBorder,
        gradient: effectiveGradient,
        boxShadow: shadows ?? defaultShadows,
      ),
      child: child,
    );

    if (blur > 0) {
      content = ClipRRect(
        borderRadius: effectiveBorderRadius,
        clipBehavior: clipBehavior,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
          child: content,
        ),
      );
    }

    if (margin != null) {
      content = Padding(padding: margin!, child: content);
    }

    return content;
  }
}

/// Ambient liquid aurora background with smoothly morphing glowing blobs.
///
/// Automatically adapts between a porcelain daylight aurora in Light mode and
/// an obsidian plasma aurora in Dark mode, honoring OS reduced-motion settings.
class AnimatedAuroraBackground extends StatefulWidget {
  final Widget child;

  const AnimatedAuroraBackground({super.key, required this.child});

  @override
  State<AnimatedAuroraBackground> createState() =>
      _AnimatedAuroraBackgroundState();
}

class _AnimatedAuroraBackgroundState extends State<AnimatedAuroraBackground>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 16),
    )..repeat();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (disableAnimations && _controller.isAnimating) {
      _controller.stop();
    } else if (!disableAnimations && !_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseColor = isDark
        ? const Color(0xFF0B0E14)
        : const Color(0xFFF3F6FC);

    return Stack(
      fit: StackFit.expand,
      children: [
        Container(color: baseColor),
        AnimatedBuilder(
          animation: _controller,
          builder: (context, _) {
            final t = _controller.value * 2 * math.pi;
            return CustomPaint(
              painter: _AuroraPainter(time: t, isDark: isDark),
              size: Size.infinite,
            );
          },
        ),
        Container(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment.center,
              radius: 1.4,
              colors: [
                Colors.transparent,
                baseColor.withValues(alpha: isDark ? 0.62 : 0.45),
              ],
            ),
          ),
        ),
        widget.child,
      ],
    );
  }
}

class _AuroraPainter extends CustomPainter {
  final double time;
  final bool isDark;

  _AuroraPainter({required this.time, required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final x1 = w * 0.25 + math.sin(time) * (w * 0.15);
    final y1 = h * 0.26 + math.cos(time * 0.8) * (h * 0.12);
    final r1 = math.min(w, h) * 0.58;
    final paint1 = Paint()
      ..shader = RadialGradient(
        colors: [
          (isDark ? const Color(0xFF00F5D4) : const Color(0xFF38BDF8))
              .withValues(alpha: isDark ? 0.20 : 0.22),
          (isDark ? const Color(0xFF00B4D8) : const Color(0xFF818CF8))
              .withValues(alpha: isDark ? 0.07 : 0.10),
          Colors.transparent,
        ],
        stops: const [0.0, 0.5, 1.0],
      ).createShader(Rect.fromCircle(center: Offset(x1, y1), radius: r1));
    canvas.drawCircle(Offset(x1, y1), r1, paint1);

    final x2 = w * 0.76 + math.cos(time * 0.7) * (w * 0.18);
    final y2 = h * 0.44 + math.sin(time * 0.9) * (h * 0.14);
    final r2 = math.min(w, h) * 0.65;
    final paint2 = Paint()
      ..shader = RadialGradient(
        colors: [
          (isDark ? const Color(0xFF7928CA) : const Color(0xFF6366F1))
              .withValues(alpha: isDark ? 0.24 : 0.18),
          (isDark ? const Color(0xFF4361EE) : const Color(0xFFA855F7))
              .withValues(alpha: isDark ? 0.09 : 0.08),
          Colors.transparent,
        ],
        stops: const [0.0, 0.55, 1.0],
      ).createShader(Rect.fromCircle(center: Offset(x2, y2), radius: r2));
    canvas.drawCircle(Offset(x2, y2), r2, paint2);

    final x3 = w * 0.42 + math.sin(time * 1.1) * (w * 0.20);
    final y3 = h * 0.80 + math.cos(time * 0.6) * (h * 0.15);
    final r3 = math.min(w, h) * 0.52;
    final paint3 = Paint()
      ..shader = RadialGradient(
        colors: [
          (isDark ? const Color(0xFFFF007F) : const Color(0xFF2DD4BF))
              .withValues(alpha: isDark ? 0.14 : 0.16),
          (isDark ? const Color(0xFF7209B7) : const Color(0xFF60A5FA))
              .withValues(alpha: isDark ? 0.05 : 0.07),
          Colors.transparent,
        ],
        stops: const [0.0, 0.6, 1.0],
      ).createShader(Rect.fromCircle(center: Offset(x3, y3), radius: r3));
    canvas.drawCircle(Offset(x3, y3), r3, paint3);
  }

  @override
  bool shouldRepaint(covariant _AuroraPainter oldDelegate) =>
      oldDelegate.time != time || oldDelegate.isDark != isDark;
}

/// Dynamic 5-bar soundwave frequency visualizer that pulses during audio.
/// When [level] is provided (real mic RMS, 0..1) bar heights follow the
/// actual input level instead of a free-running sine.
class AnimatedVoiceVisualizer extends StatefulWidget {
  final bool isActive;
  final Color color;
  final double height;

  /// Optional real input level 0..1 — overrides the synthetic animation.
  final double? level;

  const AnimatedVoiceVisualizer({
    super.key,
    required this.isActive,
    this.color = Colors.tealAccent,
    this.height = 20,
    this.level,
  });

  @override
  State<AnimatedVoiceVisualizer> createState() =>
      _AnimatedVoiceVisualizerState();
}

class _AnimatedVoiceVisualizerState extends State<AnimatedVoiceVisualizer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    if (widget.isActive) _controller.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant AnimatedVoiceVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (widget.isActive && !disableAnimations && !_controller.isAnimating) {
      _controller.repeat(reverse: true);
    } else if ((!widget.isActive || disableAnimations) &&
        _controller.isAnimating) {
      _controller.stop();
      _controller.reset();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const bars = 5;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: List.generate(bars, (i) {
            final phase = i * 0.22;
            final level = widget.level;
            final double val;
            if (!widget.isActive) {
              val = 0.28;
            } else if (level != null) {
              // Real mic level: per-bar variation around the measured RMS.
              final ripple =
                  0.55 +
                  0.45 * math.sin((_controller.value * 2 * math.pi) + phase);
              val = (0.15 + level.clamp(0.0, 1.0) * 0.85 * ripple).clamp(
                0.0,
                1.0,
              );
            } else {
              val =
                  (math.sin((_controller.value * 2 * math.pi) + phase).abs() *
                      0.7 +
                  0.3);
            }
            final barH = widget.height * val;
            return Container(
              margin: const EdgeInsets.symmetric(horizontal: 1.5),
              width: 3,
              height: barH,
              decoration: BoxDecoration(
                color: widget.color.withValues(
                  alpha: widget.isActive ? 0.92 : 0.45,
                ),
                borderRadius: BorderRadius.circular(4),
                boxShadow: widget.isActive
                    ? [
                        BoxShadow(
                          color: widget.color.withValues(alpha: 0.35),
                          blurRadius: 4,
                          spreadRadius: 0.5,
                        ),
                      ]
                    : null,
              ),
            );
          }),
        );
      },
    );
  }
}

/// Adaptive circular action button with tactile spring scale, desktop hover,
/// haptic feedback, and Light/Dark system theme contrast.
class GlassActionButton extends StatefulWidget {
  final IconData icon;
  final VoidCallback onPressed;
  final String? tooltip;
  final bool primary;
  final bool active;
  final double size;

  const GlassActionButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.primary = false,
    this.active = false,
    this.size = 44,
  });

  @override
  State<GlassActionButton> createState() => _GlassActionButtonState();
}

class _GlassActionButtonState extends State<GlassActionButton> {
  bool _isPressed = false;
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final scheme = theme.colorScheme;

    final Color iconColor;
    final Color fillColor;
    final Color borderColor;

    if (widget.primary) {
      iconColor = Colors.white;
      fillColor = scheme.primary;
      borderColor = scheme.primary.withValues(alpha: 0.85);
    } else if (widget.active) {
      iconColor = isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0F766E);
      fillColor = const Color(0xFF14B8A6)
          .withValues(alpha: isDark ? 0.26 : 0.18);
      borderColor = const Color(0xFF14B8A6)
          .withValues(alpha: isDark ? 0.65 : 0.45);
    } else {
      iconColor = scheme.onSurface;
      fillColor = isDark
          ? Colors.white.withValues(alpha: _isHovered ? 0.14 : 0.08)
          : scheme.surfaceContainerHighest.withValues(
              alpha: _isHovered ? 0.85 : 0.6,
            );
      borderColor = isDark
          ? Colors.white.withValues(alpha: 0.18)
          : scheme.outlineVariant.withValues(alpha: 0.65);
    }

    Widget btn = Semantics(
      button: true,
      label: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: GestureDetector(
          onTapDown: (_) => setState(() => _isPressed = true),
          onTapUp: (_) => setState(() => _isPressed = false),
          onTapCancel: () => setState(() => _isPressed = false),
          onTap: () {
            HapticFeedback.selectionClick();
            widget.onPressed();
          },
          child: AnimatedScale(
            scale: _isPressed ? 0.91 : (_isHovered ? 1.04 : 1.0),
            duration: const Duration(milliseconds: 130),
            curve: Curves.easeOutCubic,
            child: Container(
              width: widget.size,
              height: widget.size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: fillColor,
                border: Border.all(color: borderColor, width: 1.15),
                boxShadow: widget.primary || widget.active
                    ? [
                        BoxShadow(
                          color:
                              (widget.primary
                                      ? scheme.primary
                                      : const Color(0xFF14B8A6))
                                  .withValues(alpha: isDark ? 0.35 : 0.25),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ]
                    : null,
              ),
              child: Center(
                child: Icon(
                  widget.icon,
                  size: widget.size * 0.46,
                  color: iconColor,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    if (widget.tooltip != null) {
      btn = Tooltip(message: widget.tooltip!, child: btn);
    }

    return btn;
  }
}
