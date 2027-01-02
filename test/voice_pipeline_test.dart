import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:device_assistant/core/audio/audio_playback_service.dart';
import 'package:device_assistant/core/audio/audio_recording_service.dart';
import 'package:device_assistant/core/security/key_vault.dart';
import 'package:device_assistant/core/voice/elevenlabs_tts_provider.dart';
import 'package:device_assistant/core/voice/google_cloud_tts_provider.dart';
import 'package:device_assistant/core/voice/streaming_stt_provider.dart';
import 'package:device_assistant/core/voice/streaming_tts_provider.dart';
import 'package:device_assistant/core/voice/voice_pipeline.dart';
import 'package:device_assistant/core/voice/voice_providers.dart';
import 'package:device_assistant/core/voice/voice_session_controller.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('splitSpeechChunks', () {
    test('returns empty for blank input', () {
      expect(splitSpeechChunks(''), isEmpty);
      expect(splitSpeechChunks('   \n  '), isEmpty);
    });

    test('keeps a single sentence intact', () {
      expect(splitSpeechChunks('Hello there.'), ['Hello there.']);
    });

    test('splits on sentence boundaries and packs short sentences', () {
      final chunks = splitSpeechChunks(
        'Hi there. How are you? I am fine!',
        maxChars: 280,
      );
      expect(chunks, ['Hi there. How are you? I am fine!']);
    });

    test('packs up to maxChars then flushes', () {
      final chunks = splitSpeechChunks(
        'One two three. Four five six. Seven eight nine.',
        maxChars: 30,
      );
      expect(chunks.length, greaterThan(1));
      for (final c in chunks) {
        expect(c.length, lessThanOrEqualTo(30));
      }
      expect(
        chunks.join(' '),
        'One two three. Four five six. Seven eight nine.',
      );
    });

    test('hard-splits sentences longer than maxChars', () {
      final long = 'a' * 100;
      final chunks = splitSpeechChunks('$long.', maxChars: 30);
      expect(chunks.length, greaterThan(1));
      for (final c in chunks) {
        expect(c.length, lessThanOrEqualTo(30));
      }
    });

    test('handles punctuation followed by quotes', () {
      final chunks = splitSpeechChunks('She said "hi." Then left.');
      expect(chunks, ['She said "hi." Then left.']);
    });
  });

  group('VoiceSessionController', () {
    test('transitions idle -> listening and emits events', () async {
      final controller = VoiceSessionController();
      final events = <VoiceSessionEvent>[];
      final sub = controller.events.listen(events.add);

      controller.transition(VoiceSessionState.listening);
      expect(controller.state, VoiceSessionState.listening);
      expect(controller.isActive, isTrue);
      await pumpEventQueue();
      expect(events.single.state, VoiceSessionState.listening);

      await sub.cancel();
      controller.dispose();
    });

    test('final transcript bumps the turn id', () {
      final controller = VoiceSessionController();
      final turn0 = controller.turnId;
      controller.transition(VoiceSessionState.listening, transcript: 'hello');
      expect(controller.turnId, turn0 + 1);
      expect(controller.isCurrentTurn(turn0 + 1), isTrue);
      expect(controller.isCurrentTurn(turn0), isFalse);
      controller.dispose();
    });

    test('interim partials update lastPartial without bumping turn', () {
      final controller = VoiceSessionController();
      final turn = controller.turnId;
      controller.transition(VoiceSessionState.listening, partial: 'hel');
      expect(controller.lastPartial, 'hel');
      expect(controller.turnId, turn);
      controller.dispose();
    });

    test('resumeListening keeps the current turn', () {
      final controller = VoiceSessionController();
      controller.transition(
        VoiceSessionState.listening,
        transcript: 'question',
      );
      final turn = controller.turnId;
      controller.transition(VoiceSessionState.speaking);
      controller.resumeListening();
      expect(controller.state, VoiceSessionState.listening);
      expect(controller.turnId, turn);
      controller.dispose();
    });
  });

  group('VoiceProviders', () {
    late KeyVault vault;

    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      vault = KeyVault(skipEnvFallback: true);
    });

    test('byId resolves known providers and rejects unknowns', () {
      expect(VoiceProviders.byId('deepgram')?.role, 'stt');
      expect(VoiceProviders.byId('cartesia')?.role, 'tts');
      expect(VoiceProviders.byId('elevenlabs')?.role, 'tts');
      expect(VoiceProviders.byId('openai'), isNull);
      expect(VoiceProviders.byId('device'), isNull);
      expect(VoiceProviders.byId(null), isNull);
    });

    test('resolve returns null without an API key', () async {
      final cfg = await VoiceProviders.resolve(vault, VoiceProviders.deepgram);
      expect(cfg, isNull);
    });

    test('resolve picks up vault key with spec defaults', () async {
      await vault.setByokApiKey('deepgram', 'dg-test-key');
      final cfg = await VoiceProviders.resolve(vault, VoiceProviders.deepgram);
      expect(cfg, isNotNull);
      expect(cfg!.apiKey, 'dg-test-key');
      expect(cfg.model, 'nova-3');
      expect(cfg.voice, isEmpty);
    });

    test('resolve honors voice model/voice/base_url overrides', () async {
      await vault.setByokApiKey('cartesia', 'ct-test-key');
      await vault.setVoiceSetting('cartesia', 'model', 'sonic-2');
      await vault.setVoiceSetting('cartesia', 'voice', 'voice-123');
      await vault.setVoiceSetting(
        'cartesia',
        'base_url',
        'wss://proxy.example/tts',
      );
      final cfg = await VoiceProviders.resolve(vault, VoiceProviders.cartesia);
      expect(cfg!.model, 'sonic-2');
      expect(cfg.voice, 'voice-123');
      expect(cfg.baseUrl, 'wss://proxy.example/tts');
    });

    test('voice provider prefs default to BYOK cloud providers', () async {
      expect(await vault.getVoiceSttProvider(), 'deepgram');
      expect(await vault.getVoiceTtsProvider(), 'cartesia');
      await vault.setVoiceSttProvider('deepgram');
      await vault.setVoiceTtsProvider('elevenlabs');
      expect(await vault.getVoiceSttProvider(), 'deepgram');
      expect(await vault.getVoiceTtsProvider(), 'elevenlabs');
      // Removed provider ids migrate back to the default.
      await vault.setVoiceTtsProvider('openai');
      expect(await vault.getVoiceTtsProvider(), 'cartesia');
    });
  });

  group('ElevenLabsTtsProvider', () {
    test('synthesize streams PCM chunks aligned to 2 bytes', () async {
      // Odd-sized first chunk + even tail exercises the pending-byte carry.
      final pcm = Uint8List.fromList(List.generate(100, (i) => i % 256));
      final client = MockClient.streaming((request, bodyStream) async {
        expect(request.url.path, contains('text-to-speech/'));
        expect(request.url.queryParameters['output_format'], 'pcm_24000');
        expect(request.headers['xi-api-key'], 'el-key');
        final raw = await bodyStream.bytesToString();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        expect(body['model_id'], 'eleven_flash_v2_5');
        // Split the body into awkward chunk sizes.
        return http.StreamedResponse(
          Stream.fromIterable([pcm.sublist(0, 33), pcm.sublist(33)]),
          200,
        );
      });

      final provider = ElevenLabsTtsProvider(
        apiKey: 'el-key',
        voiceId: 'voice-1',
        client: client,
      );
      final chunks = await provider.synthesize('hello world').toList();
      final total = chunks.fold<int>(0, (sum, c) => sum + c.length);
      expect(total, pcm.length);
      for (final c in chunks) {
        expect(c.length % 2, 0);
      }
      await provider.close();
    });

    test('synthesize surfaces HTTP errors', () async {
      final client = MockClient((request) async {
        return http.Response('unauthorized', 401);
      });
      final provider = ElevenLabsTtsProvider(
        apiKey: 'bad',
        voiceId: 'voice-1',
        client: client,
      );
      await expectLater(
        provider.synthesize('hi').toList(),
        throwsA(isA<Exception>()),
      );
      await provider.close();
    });
  });

  group('GoogleCloudTtsProvider', () {
    test(
      'synthesize posts synthesize request and decodes audioContent',
      () async {
        final pcm = Uint8List.fromList(List.generate(200, (i) => i % 256));
        final client = MockClient((request) async {
          expect(request.url.path, endsWith('/text:synthesize'));
          expect(request.headers['x-goog-api-key'], 'gcp-key');
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['voice']['name'], 'en-US-Neural2-A');
          expect(body['voice']['languageCode'], 'en-US');
          expect(body['audioConfig']['audioEncoding'], 'LINEAR16');
          expect(body['audioConfig']['sampleRateHertz'], 24000);
          return http.Response(
            jsonEncode({'audioContent': base64Encode(pcm)}),
            200,
          );
        });

        final provider = GoogleCloudTtsProvider(
          apiKey: 'gcp-key',
          client: client,
        );
        final chunks = await provider.synthesize('hello world').toList();
        final total = chunks.fold<int>(0, (sum, c) => sum + c.length);
        expect(total, pcm.length);
        await provider.close();
      },
    );

    test('languageCodeForVoice extracts embedded locale', () {
      expect(
        GoogleCloudTtsProvider.languageCodeForVoice('en-US-Neural2-A', 'en-US'),
        'en-US',
      );
      expect(
        GoogleCloudTtsProvider.languageCodeForVoice('en-GB-Wavenet-B', 'en-US'),
        'en-GB',
      );
      expect(
        GoogleCloudTtsProvider.languageCodeForVoice('custom-voice', 'en-US'),
        'en-US',
      );
    });

    test('synthesize surfaces HTTP errors', () async {
      final client = MockClient((request) async {
        return http.Response('forbidden', 403);
      });
      final provider = GoogleCloudTtsProvider(apiKey: 'bad', client: client);
      await expectLater(
        provider.synthesize('hi').toList(),
        throwsA(isA<Exception>()),
      );
      await provider.close();
    });
  });

  group('VoicePipeline', () {
    setUp(() {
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

    VoicePipeline buildPipeline(FakeSttProvider stt) {
      return VoicePipeline(
        stt: stt,
        recorder: AudioRecordingService(),
        playback: AudioPlaybackService(),
        controller: VoiceSessionController(),
      );
    }

    test('speak and markThinking are no-ops before start', () async {
      final pipeline = buildPipeline(FakeSttProvider());
      await pipeline.speak('hello');
      pipeline.markThinking();
      expect(pipeline.controller.state, VoiceSessionState.idle);
      expect(pipeline.isRunning, isFalse);
      await pipeline.dispose();
    });

    test(
      'start returns false and releases STT when mic is unavailable',
      () async {
        final stt = FakeSttProvider();
        final pipeline = buildPipeline(stt);
        // The mocked record channel grants no permission / no stream, so
        // startStreaming fails after the STT transport opened.
        final ok = await pipeline.start();
        expect(ok, isFalse);
        expect(stt.connected, isFalse);
        expect(pipeline.isRunning, isFalse);
        await pipeline.dispose();
      },
    );
  });
}

/// Minimal fake STT provider — no transport, events driven by hand.
class FakeSttProvider implements StreamingSttProvider {
  final _events = StreamController<SttEvent>.broadcast();
  bool connected = false;

  @override
  Stream<SttEvent> get events => _events.stream;
  @override
  bool get isConnected => connected;
  @override
  Future<void> connect() async {
    connected = true;
  }

  @override
  void addAudio(Uint8List chunk) {}

  void emit(SttEvent event) => _events.add(event);

  @override
  Future<void> close() async {
    connected = false;
    await _events.close();
  }
}
