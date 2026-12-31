import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/audio/audio_recording_service.dart';
import 'package:device_assistant/core/security/key_vault.dart';
import 'package:device_assistant/features/voice/voice_session_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  VoiceSessionManager buildManager({
    void Function(String)? onUtterance,
    void Function(String)? onError,
  }) {
    return VoiceSessionManager(
      keyVault: KeyVault(skipEnvFallback: true),
      recorder: AudioRecordingService(),
      playbackResolver: () => null,
      onUtterance: onUtterance ?? (_) {},
      onError: onError,
    );
  }

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (MethodCall methodCall) async => null,
        );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          null,
        );
  });

  group('VoiceSessionManager', () {
    test('toggle fails gracefully with no providers configured', () async {
      String? error;
      final m = buildManager(onError: (e) => error = e);
      await m.toggle();
      expect(m.isActive, isFalse);
      expect(m.mode, VoiceMode.off);
      expect(error, isNotNull);
      m.dispose();
    });

    test('speak is a no-op with no session and no TTS configured', () async {
      final m = buildManager();
      await m.speak('**Hello** there.');
      expect(m.isAssistantSpeaking, isFalse);
      m.dispose();
    });

    test('mute and interrupt are safe without a pipeline', () {
      final m = buildManager();
      m.setMicMuted(true);
      expect(m.muted, isFalse);
      m.clearLiveTranscript();
      m.dispose();
    });

    test('stop is idempotent', () async {
      final m = buildManager();
      await m.stop();
      await m.stop();
      expect(m.isActive, isFalse);
      m.dispose();
    });

    test('notify after dispose does not throw', () async {
      final m = buildManager();
      m.dispose();
      // _stop() runs async inside dispose — its notifications must be
      // swallowed by the disposed guard rather than throwing.
      await Future<void>.delayed(Duration.zero);
    });
  });
}
