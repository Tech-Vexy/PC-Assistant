import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'streaming_tts_provider.dart';

/// ElevenLabs streaming TTS via `POST /v1/text-to-speech/{voice}/stream`
/// with `output_format=pcm_24000` — raw 24 kHz PCM16 mono, matching
/// [AudioPlaybackService]. One HTTP request per utterance chunk; Flash
/// models keep first-byte latency low.
class ElevenLabsTtsProvider extends StreamingTtsProvider {
  final String apiKey;
  final String voiceId;
  final String modelId;
  final String baseUrl;
  final http.Client _client;

  ElevenLabsTtsProvider({
    required this.apiKey,
    required this.voiceId,
    this.modelId = 'eleven_flash_v2_5',
    this.baseUrl = 'https://api.elevenlabs.io/v1',
    http.Client? client,
  }) : _client = client ?? http.Client();

  @override
  Stream<Uint8List> synthesize(String text) async* {
    final uri = Uri.parse(
      '$baseUrl/text-to-speech/$voiceId/stream',
    ).replace(queryParameters: {'output_format': 'pcm_24000'});

    final request = http.Request('POST', uri)
      ..headers['xi-api-key'] = apiKey
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode({
        'text': text,
        'model_id': modelId,
      });

    final response = await _client.send(request);
    if (response.statusCode != 200) {
      final body = await response.stream.bytesToString();
      throw Exception(
        'ElevenLabs TTS HTTP ${response.statusCode}: '
        '${body.length > 200 ? body.substring(0, 200) : body}',
      );
    }

    // Stream raw PCM; carry a dangling byte so chunks stay sample-aligned.
    var pending = <int>[];
    await for (final chunk in response.stream) {
      pending.addAll(chunk);
      final aligned = pending.length - (pending.length % 2);
      if (aligned > 0) {
        yield Uint8List.fromList(pending.sublist(0, aligned));
        pending = pending.sublist(aligned);
      }
    }
    if (pending.isNotEmpty) {
      yield Uint8List.fromList(pending);
    }
  }

  @override
  Future<void> close() async {
    _client.close();
  }
}
