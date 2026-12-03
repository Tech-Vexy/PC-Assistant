import 'dart:math' as math;
import 'dart:ui';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../theme/zen_theme.dart';
import 'glass_container.dart';

/// Interactive multi-layer glassmorphic orb with expanding sound ripples,
/// specular reflections, adaptive Cupertino/Material iconography, and Light/Dark
/// system theme support.
class AnimatedGlassOrb extends StatefulWidget {
  final bool isConnected;
  final bool isListening;
  final bool isSpeaking;
  final bool isConnecting;
  final bool isThinking;
  final double size;
  final VoidCallback onTap;

  const AnimatedGlassOrb({
    super.key,
    required this.isConnected,
    required this.isListening,
    required this.isSpeaking,
    required this.isConnecting,
    this.isThinking = false,
    this.size = 140.0,
    required this.onTap,
  });

  @override
  State<AnimatedGlassOrb> createState() => _AnimatedGlassOrbState();
}

class _AnimatedGlassOrbState extends State<AnimatedGlassOrb>
    with TickerProviderStateMixin {
  late final AnimationController _pulseController;
  late final AnimationController _rotationController;
  late final AnimationController _rippleController;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat(reverse: true);

    _rotationController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    )..repeat();

    _rippleController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2400),
    );

    if (_isVoiceActive) _rippleController.repeat();
  }

  bool get _isVoiceActive =>
      widget.isConnected ||
      widget.isListening ||
      widget.isSpeaking ||
      widget.isThinking ||
      widget.isConnecting;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimations();
  }

  @override
  void didUpdateWidget(covariant AnimatedGlassOrb oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimations();
  }

  void _syncAnimations() {
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (disableAnimations) {
      if (_pulseController.isAnimating) _pulseController.stop();
      if (_rotationController.isAnimating) _rotationController.stop();
      if (_rippleController.isAnimating) _rippleController.stop();
      return;
    }

    if (!_pulseController.isAnimating) {
      _pulseController.repeat(reverse: true);
    }
    if (!_rotationController.isAnimating) {
      _rotationController.repeat();
    }
    if (_isVoiceActive && !_rippleController.isAnimating) {
      _rippleController.repeat();
    } else if (!_isVoiceActive && _rippleController.isAnimating) {
      _rippleController.stop();
      _rippleController.reset();
    }
  }

  @override
  void dispose() {
    _pulseController.dispose();
    _rotationController.dispose();
    _rippleController.dispose();
    super.dispose();
  }

  String get _semanticsLabel {
    if (widget.isConnecting) return 'Connecting to Zen Live';
    if (widget.isThinking) return 'Zen is thinking';
    if (widget.isSpeaking) return 'Zen is speaking. Tap to stop';
    if (widget.isListening || widget.isConnected) {
      return 'Zen is listening. Tap to disconnect';
    }
    return 'Activate Zen voice assistant';
  }

  @override
  Widget build(BuildContext context) {
    final active = _isVoiceActive;
    final isDark = ZenAdaptive.isDark(context);
    final isCupertino = ZenAdaptive.isCupertino(context);

    final orbColors = widget.isConnecting
        ? [
            const Color(0xFF4CC9F0),
            const Color(0xFF4361EE),
            const Color(0xFF3F37C9),
          ]
        : widget.isSpeaking
            ? [
                const Color(0xFFFFB703),
                const Color(0xFFFB8500),
                const Color(0xFFD90429),
              ]
            : widget.isThinking
                ? [
                    const Color(0xFFC77DFF),
                    const Color(0xFF9D4EDD),
                    const Color(0xFF5A189A),
                  ]
                : widget.isListening
                    ? [
                        const Color(0xFF00F5D4),
                        const Color(0xFF06D6A0),
                        const Color(0xFF118AB2),
                      ]
                    : widget.isConnected
                        ? [
                            const Color(0xFF00B4D8),
                            const Color(0xFF0077B6),
                            const Color(0xFF4361EE),
                          ]
                        : isDark
                            ? [
                                const Color(0xFF6366F1),
                                const Color(0xFF3730A3),
                                const Color(0xFF1E1B4B),
                              ]
                            : [
                                const Color(0xFF818CF8),
                                const Color(0xFF4F46E5),
                                const Color(0xFF312E81),
                              ];

    final glowColor = widget.isConnecting
        ? const Color(0xFF4895EF)
        : widget.isSpeaking
            ? const Color(0xFFFFB703)
            : widget.isThinking
                ? const Color(0xFFC77DFF)
                : widget.isListening
                    ? const Color(0xFF00F5D4)
                    : widget.isConnected
                        ? const Color(0xFF00B4D8)
                        : const Color(0xFF6366F1);

    final orbSize = widget.size;
    final containerSize = orbSize + 76.0;

    return Semantics(
      button: true,
      liveRegion: true,
      label: _semanticsLabel,
      child: Center(
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutBack,
          width: containerSize,
          height: containerSize,
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (active) ...[
                _buildRippleRing(0.0, glowColor, orbSize),
                _buildRippleRing(0.33, glowColor, orbSize),
                _buildRippleRing(0.66, glowColor, orbSize),
              ],
              AnimatedBuilder(
                animation: _pulseController,
                builder: (context, _) {
                  final pulse = 0.86 + (_pulseController.value * 0.26);
                  return Container(
                    width: orbSize * pulse,
                    height: orbSize * pulse,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: glowColor.withValues(
                            alpha: active ? 0.42 : (isDark ? 0.22 : 0.28),
                          ),
                          blurRadius: active ? 44 : 26,
                          spreadRadius: active ? 10 : 3,
                        ),
                      ],
                    ),
                  );
                },
              ),
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () {
                    HapticFeedback.mediumImpact();
                    widget.onTap();
                  },
                  child: AnimatedBuilder(
                    animation: _pulseController,
                    builder: (context, _) {
                      final scale =
                          active ? 1.0 + (_pulseController.value * 0.055) : 1.0;
                      return Transform.scale(
                        scale: scale,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(orbSize / 2),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 320),
                              curve: Curves.easeOutCubic,
                              width: orbSize,
                              height: orbSize,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: RadialGradient(
                                  center: const Alignment(-0.35, -0.45),
                                  radius: 0.95,
                                  colors: [
                                    Colors.white.withValues(alpha: 0.52),
                                    ...orbColors.map(
                                      (c) => c.withValues(alpha: 0.78),
                                    ),
                                    (isDark
                                            ? const Color(0xFF0A0C12)
                                            : const Color(0xFF1E1B4B))
                                        .withValues(alpha: 0.86),
                                  ],
                                  stops: const [0.0, 0.2, 0.5, 0.8, 1.0],
                                ),
                                border: Border.all(
                                  color: Colors.white.withValues(
                                    alpha: isDark ? 0.36 : 0.65,
                                  ),
                                  width: 1.8,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: (isDark
                                            ? Colors.black
                                            : const Color(0xFF312E81))
                                        .withValues(
                                      alpha: isDark ? 0.38 : 0.24,
                                    ),
                                    blurRadius: 20,
                                    offset: const Offset(0, 10),
                                  ),
                                ],
                              ),
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  AnimatedBuilder(
                                    animation: _rotationController,
                                    builder: (context, _) {
                                      return Transform.rotate(
                                        angle: _rotationController.value *
                                            2 *
                                            math.pi,
                                        child: Align(
                                          alignment: Alignment.topRight,
                                          child: Container(
                                            width: orbSize * 0.3,
                                            height: orbSize * 0.3,
                                            margin: EdgeInsets.all(
                                              orbSize * 0.1,
                                            ),
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              gradient: RadialGradient(
                                                colors: [
                                                  Colors.white
                                                      .withValues(alpha: 0.5),
                                                  Colors.white
                                                      .withValues(alpha: 0.0),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                  _buildOrbCenterIcon(
                                    orbSize: orbSize,
                                    active: active,
                                    glowColor: glowColor,
                                    isCupertino: isCupertino,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOrbCenterIcon({
    required double orbSize,
    required bool active,
    required Color glowColor,
    required bool isCupertino,
  }) {
    if (widget.isConnecting) {
      return SizedBox(
        width: orbSize * 0.28,
        height: orbSize * 0.28,
        child: isCupertino
            ? const CupertinoActivityIndicator(
                color: Colors.white,
                radius: 14,
              )
            : const CircularProgressIndicator(
                color: Colors.white,
                strokeWidth: 3.0,
              ),
      );
    }

    if (widget.isThinking) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isCupertino ? CupertinoIcons.sparkles : Icons.auto_awesome,
            size: orbSize * 0.26,
            color: Colors.white,
            shadows: [Shadow(color: glowColor, blurRadius: 16)],
          ),
          const SizedBox(height: 4),
          AnimatedVoiceVisualizer(
            isActive: true,
            color: glowColor,
            height: 12,
          ),
        ],
      );
    }

    if (widget.isSpeaking) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isCupertino
                ? CupertinoIcons.speaker_2_fill
                : Icons.volume_up_rounded,
            size: orbSize * 0.28,
            color: Colors.white,
            shadows: [Shadow(color: glowColor, blurRadius: 16)],
          ),
          const SizedBox(height: 4),
          AnimatedVoiceVisualizer(
            isActive: true,
            color: glowColor,
            height: 14,
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          active
              ? (isCupertino ? CupertinoIcons.waveform : Icons.graphic_eq)
              : (isCupertino ? CupertinoIcons.mic : Icons.mic_none_rounded),
          size: orbSize * 0.28,
          color: Colors.white,
          shadows: [Shadow(color: glowColor, blurRadius: 12)],
        ),
        if (active) ...[
          const SizedBox(height: 4),
          AnimatedVoiceVisualizer(
            isActive: active,
            color: glowColor,
            height: 12,
          ),
        ],
      ],
    );
  }

  Widget _buildRippleRing(double delay, Color color, double baseSize) {
    return AnimatedBuilder(
      animation: _rippleController,
      builder: (context, _) {
        final progress = (_rippleController.value + delay) % 1.0;
        final size = baseSize + (progress * 64.0);
        final opacity = (1.0 - progress).clamp(0.0, 1.0) * 0.42;

        return Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: color.withValues(alpha: opacity),
              width: 1.5,
            ),
          ),
        );
      },
    );
  }
}
