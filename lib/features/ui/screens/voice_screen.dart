import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../../core/voice/voice_session_controller.dart';
import '../../voice/voice_session_manager.dart';
import '../theme/zen_theme.dart';
import '../widgets/animated_glass_orb.dart';
import '../widgets/glass_container.dart';

/// Immersive full-page voice mode — the "first-class" voice surface.
///
/// Shares the [VoiceSessionManager] owned by `HomeScreen`, so the session
/// keeps running when this screen is popped (the home orb stays live).
/// Supports continuous hands-free conversation: the cloud pipeline returns
/// to `listening` automatically after each spoken reply.
class VoiceScreen extends StatelessWidget {
  final VoiceSessionManager voice;

  const VoiceScreen({super.key, required this.voice});

  String _statusText(VoiceSessionManager v) {
    if (v.toggling) return 'Connecting…';
    if (v.isThinking) return 'Thinking…';
    if (v.sessionState == VoiceSessionState.speaking ||
        v.isAssistantSpeaking) {
      return 'Speaking… tap to interrupt';
    }
    if (v.userSpeaking) return 'Listening to you…';
    if (v.isActive) {
      return v.mode == VoiceMode.cloud
          ? 'Live — speak naturally, I\'m always listening'
          : 'Listening for your command';
    }
    return 'Tap the orb to start a voice session';
  }

  void _onOrbTap(BuildContext context, VoiceSessionManager v) {
    HapticFeedback.selectionClick();
    if (v.isCloud && v.sessionState == VoiceSessionState.speaking) {
      unawaited(v.interruptSpeaking());
      return;
    }
    unawaited(v.toggle());
  }

  @override
  Widget build(BuildContext context) {
    final isCupertino = ZenAdaptive.isCupertino(context);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: AnimatedAuroraBackground(
        child: SafeArea(
          child: ListenableBuilder(
            listenable: voice,
            builder: (context, _) {
              final v = voice;
              final levelActive =
                  v.userSpeaking || v.micLevel > 0.03;
              return Column(
                children: [
                  // Top bar
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                    child: Row(
                      children: [
                        IconButton(
                          icon: Icon(
                            isCupertino
                                ? CupertinoIcons.xmark
                                : Icons.close_rounded,
                          ),
                          tooltip: 'Back to chat',
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                        Expanded(
                          child: Text(
                            'Voice',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 17,
                              color: scheme.onSurface,
                            ),
                          ),
                        ),
                        if (v.providerSummary.isNotEmpty)
                          Container(
                            margin: const EdgeInsets.only(right: 8),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.primary.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color:
                                    scheme.primary.withValues(alpha: 0.35),
                              ),
                            ),
                            child: Text(
                              v.providerSummary,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: scheme.primary,
                              ),
                            ),
                          ),
                        const SizedBox(width: 48),
                      ],
                    ),
                  ),

                  // Orb + status
                  Expanded(
                    child: Center(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            AnimatedGlassOrb(
                              size: 210,
                              isConnected: v.isActive,
                              isListening: v.isActive &&
                                  (v.userSpeaking ||
                                      v.sessionState ==
                                          VoiceSessionState.listening),
                              isSpeaking: v.isAssistantSpeaking,
                              isConnecting: v.toggling,
                              isThinking: v.isThinking,
                              onTap: () => _onOrbTap(context, v),
                            ),
                            const SizedBox(height: 14),
                            Text(
                              _statusText(v),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: scheme.onSurface,
                              ),
                            ),
                            const SizedBox(height: 18),
                            _buildCaptionCard(context, v, levelActive),
                          ],
                        ),
                      ),
                    ),
                  ),

                  // Controls
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (v.isCloud)
                          GlassActionButton(
                            icon: v.muted
                                ? Icons.mic_off_rounded
                                : Icons.mic_rounded,
                            tooltip: v.muted ? 'Unmute mic' : 'Mute mic',
                            active: v.muted,
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              v.setMicMuted(!v.muted);
                            },
                          ),
                        if (v.isCloud) const SizedBox(width: 28),
                        GlassActionButton(
                          icon: Icons.stop_rounded,
                          tooltip: 'End voice session',
                          primary: true,
                          onPressed: () {
                            HapticFeedback.mediumImpact();
                            unawaited(v.stop());
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildCaptionCard(
    BuildContext context,
    VoiceSessionManager v,
    bool levelActive,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = ZenAdaptive.isDark(context);
    final hasCaption = v.spokenText.isNotEmpty || v.liveTranscript.isNotEmpty;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 180),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          decoration: BoxDecoration(
            color: (isDark ? Colors.black : Colors.white)
                .withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Real mic level meter while the user is talking.
              Center(
                child: AnimatedVoiceVisualizer(
                  isActive: levelActive,
                  level: v.micLevel,
                  color: scheme.primary,
                  height: 22,
                ),
              ),
              const SizedBox(height: 10),
              if (v.spokenText.isNotEmpty) ...[
                _captionLine('Zen', v.spokenText, scheme.primary),
                const SizedBox(height: 8),
              ],
              if (v.liveTranscript.isNotEmpty)
                _captionLine('You', v.liveTranscript, scheme.tertiary),
              if (!hasCaption && v.isActive)
                Text(
                  v.mode == VoiceMode.cloud
                      ? 'Just start talking — no wake word needed.'
                      : 'Say your wake word, then your command.',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontStyle: FontStyle.italic,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              if (v.lastError != null && v.lastError!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  v.lastError!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: scheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _captionLine(String who, String text, Color color) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$who: ',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(fontSize: 13, height: 1.35),
          ),
        ),
      ],
    );
  }
}
