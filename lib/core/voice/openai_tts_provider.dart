import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'streaming_tts_provider.dart';

/// OpenAI-compatible streaming TTS via `POST {baseUrl}/audio/speech` with
/// `response_format: "pcm"` (raw 24 kHz PCM16 mono, matching
/// [AudioPlaybackService]). Works with OpenAI and any BYOK-compatible proxy
/// or self-hosted endpoint.
class OpenAiTtsProvider extends StreamingTtsProvider {
  final String apiKey;
  final String voiceId;
  final String modelId;
  final String baseUrl;
  final http.Client _client;

  OpenAiTtsProvider({
    required this.apiKey,
    this.voiceId = 'alloy',
    this.modelId = 'gpt-4o-mini-tts',
    this.baseUrl = 'https://api.openai.com/v1',
    http.Client? client,
  }) : _client = client ?? http.Client();

  @override
  Stream<Uint8List> synthesize(String text) async* {
    final normalizedBase = baseUrl.replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.parse('$normalizedBase/audio/speech');

    final request = http.Request('POST', uri)
      ..headers['Authorization'] = 'Bearer $apiKey'
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode({
        'model': modelId,
        'voice': voiceId,
        'input': text,
        'response_format': 'pcm',
      });

    final response = await _client.send(request);
    if (response.statusCode != 200) {
      final body = await response.stream.bytesToString();
      throw Exception(
        'OpenAI TTS HTTP ${response.statusCode}: '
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
