import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/status.dart' as ws_status;

import 'streaming_tts_provider.dart';

/// Cartesia Sonic streaming TTS over the contexts WebSocket API
/// (`wss://api.cartesia.ai/tts/websocket`).
///
/// One persistent connection carries many utterance "contexts" (each with a
/// unique `context_id`); every request gets `continue:false` so audio for
/// that utterance streams back as base64 `chunk` messages until `done`.
/// Output is configured as raw `pcm_s16le` at 24 kHz to match
/// [AudioPlaybackService].
class CartesiaTtsProvider extends StreamingTtsProvider {
  final String apiKey;
  final String voiceId;
  final String modelId;
  final String language;
  final int sampleRate;
  final String cartesiaVersion;
  final String baseUrl;

  IOWebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  bool _closed = false;
  int _contextCounter = 0;

  /// context_id → live utterance sink.
  final Map<String, StreamController<Uint8List>> _contexts = {};

  CartesiaTtsProvider({
    required this.apiKey,
    required this.voiceId,
    this.modelId = 'sonic-3',
    this.language = 'en',
    this.sampleRate = 24000,
    this.cartesiaVersion = '2025-04-16',
    this.baseUrl = 'wss://api.cartesia.ai/tts/websocket',
  });

  Uri get _uri => Uri.parse(baseUrl).replace(
        queryParameters: {
          'api_key': apiKey,
          'cartesia_version': cartesiaVersion,
        },
      );

  Future<void> _ensureConnected() async {
    if (_channel != null || _closed) return;
    final channel = IOWebSocketChannel.connect(_uri);
    _channel = channel;
    _sub = channel.stream.listen(
      _onMessage,
      onError: (Object e) {
        _failAll(e.toString());
      },
      onDone: () {
        _channel = null;
        _failAll('Cartesia TTS connection closed');
      },
    );
    // Wait for the socket to be usable.
    await channel.ready;
  }

  void _failAll(String message) {
    for (final controller in _contexts.values) {
      if (!controller.isClosed) controller.addError(message);
    }
    _contexts.clear();
  }

  void _onMessage(dynamic raw) {
    if (raw is! String) return;
    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      msg = decoded;
    } catch (_) {
      return;
    }
    final contextId = msg['context_id']?.toString();
    final controller =
        contextId == null ? null : _contexts[contextId];
    if (controller == null) return;

    switch (msg['type']?.toString()) {
      case 'chunk':
        final data = msg['data']?.toString();
        if (data != null && data.isNotEmpty) {
          try {
            controller.add(base64Decode(data));
          } catch (_) {}
        }
        return;
      case 'done':
        _contexts.remove(contextId);
        if (!controller.isClosed) controller.close();
        return;
      case 'error':
        _contexts.remove(contextId);
        if (!controller.isClosed) {
          controller.addError(
            msg['message']?.toString() ??
                msg['title']?.toString() ??
                'Cartesia TTS error',
          );
          controller.close();
        }
        return;
      // 'flush_done' and timestamp/metadata frames carry no audio.
    }
  }

  @override
  Stream<Uint8List> synthesize(String text) {
    final contextId =
        'ctx_${DateTime.now().microsecondsSinceEpoch}_${_contextCounter++}';
    late final StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>(onCancel: () {
      // Consumer walked away (barge-in / interrupted reply) — stop Cartesia
      // from streaming audio nobody will play.
      _contexts.remove(contextId);
      cancelContext(contextId);
    });
    _contexts[contextId] = controller;

    () async {
      try {
        await _ensureConnected();
        _channel?.sink.add(jsonEncode({
          'model_id': modelId,
          'transcript': text,
          'voice': voiceId,
          'language': language,
          'context_id': contextId,
          'output_format': {
            'container': 'raw',
            'encoding': 'pcm_s16le',
            'sample_rate': sampleRate,
          },
          'continue': false,
        }));
      } catch (e) {
        _contexts.remove(contextId);
        if (!controller.isClosed) {
          controller.addError(e.toString());
          controller.close();
        }
      }
    }();

    return controller.stream;
  }

  /// Cancels an in-flight context (barge-in). Safe when unknown.
  void cancelContext(String? contextId) {
    if (contextId == null) return;
    try {
      _channel?.sink.add(jsonEncode({
        'context_id': contextId,
        'cancel': true,
      }));
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    _closed = true;
    _failAll('Provider closed');
    await _sub?.cancel();
    _sub = null;
    try {
      await _channel?.sink.close(ws_status.normalClosure);
    } catch (_) {}
    _channel = null;
  }
}
