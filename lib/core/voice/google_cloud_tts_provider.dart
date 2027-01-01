import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'streaming_tts_provider.dart';

/// Google Cloud Text-to-Speech via `POST /v1/text:synthesize` with an API
/// key (`x-goog-api-key` header). Returns base64 `LINEAR16` PCM which is
/// decoded and re-chunked for [AudioPlaybackService] (24 kHz PCM16 mono).
/// One HTTP request per utterance chunk — the API is not streaming, but
/// Flash-tier latency is acceptable for reply playback.
class GoogleCloudTtsProvider extends StreamingTtsProvider {
  final String apiKey;

  /// Voice name, e.g. 'en-US-Neural2-A', 'en-GB-Wavenet-B', or a custom
  /// voice resource name. When it doesn't embed a language/region prefix,
  /// [languageCode] is used instead.
  final String voiceName;
  final String languageCode;
  final String baseUrl;
  final http.Client _client;

  GoogleCloudTtsProvider({
    required this.apiKey,
    this.voiceName = 'en-US-Neural2-A',
    this.languageCode = 'en-US',
    this.baseUrl = 'https://texttospeech.googleapis.com/v1',
    http.Client? client,
  }) : _client = client ?? http.Client();

  /// Extracts `ll-RR`/`ll-RRRR` style language code embedded in a Google
  /// voice name ('en-US-Neural2-A' → 'en-US'); falls back to [fallback].
  static String languageCodeForVoice(String voiceName, String fallback) {
    final parts = voiceName.split('-');
    if (parts.length >= 2 &&
        parts[0].length >= 2 &&
        RegExp(r'^[A-Za-z]{2,3}$').hasMatch(parts[0]) &&
        RegExp(r'^[A-Z]{2,4}$').hasMatch(parts[1])) {
      return '${parts[0]}-${parts[1]}';
    }
    return fallback;
  }

  @override
  Stream<Uint8List> synthesize(String text) async* {
    final lang = languageCodeForVoice(voiceName, languageCode);
    final response = await _client
        .post(
          Uri.parse('$baseUrl/text:synthesize'),
          headers: {
            'x-goog-api-key': apiKey,
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'input': {'text': text},
            'voice': {'languageCode': lang, 'name': voiceName},
            'audioConfig': {
              'audioEncoding': 'LINEAR16',
              'sampleRateHertz': 24000,
            },
          }),
        )
        .timeout(const Duration(seconds: 30));

    if (response.statusCode != 200) {
      final body = response.body;
      throw Exception(
        'Google Cloud TTS HTTP ${response.statusCode}: '
        '${body.length > 200 ? body.substring(0, 200) : body}',
      );
    }

    final decoded = jsonDecode(response.body);
    final audioContent = decoded is Map ? decoded['audioContent'] : null;
    if (audioContent is! String || audioContent.isEmpty) {
      throw Exception('Google Cloud TTS returned no audioContent');
    }

    final pcm = base64Decode(audioContent);
    // Yield in ~64 KiB slices so playback starts promptly on long replies.
    const slice = 64 * 1024;
    for (var i = 0; i < pcm.length; i += slice) {
      final end = i + slice > pcm.length ? pcm.length : i + slice;
      yield Uint8List.sublistView(pcm, i, end);
    }
  }

  @override
  Future<void> close() async {
    _client.close();
  }
}
