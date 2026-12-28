import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/status.dart' as ws_status;

import 'streaming_stt_provider.dart';

/// Deepgram Nova streaming STT over `wss://api.deepgram.com/v1/listen`.
///
/// Wire format: binary audio frames out (linear16 PCM), JSON `Results` /
/// `UtteranceEnd` / `Error` messages in. Auth is `Authorization: Token <key>`.
class DeepgramSttProvider extends StreamingSttProvider {
  final String apiKey;
  final String model;
  final int sampleRate;
  final String baseUrl;

  IOWebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  final StreamController<SttEvent> _events =
      StreamController<SttEvent>.broadcast();
  bool _closed = false;

  DeepgramSttProvider({
    required this.apiKey,
    this.model = 'nova-3',
    this.sampleRate = 24000,
    this.baseUrl = 'wss://api.deepgram.com/v1/listen',
  });

  @override
  Stream<SttEvent> get events => _events.stream;

  @override
  bool get isConnected => _channel != null;

  Uri get _uri => Uri.parse(baseUrl).replace(
        queryParameters: {
          'model': model,
          'encoding': 'linear16',
          'sample_rate': '$sampleRate',
          'channels': '1',
          'interim_results': 'true',
          'punctuate': 'true',
          'smart_format': 'true',
          'utterance_end_ms': '1000',
          'endpointing': '300',
        },
      );

  @override
  Future<void> connect() async {
    if (_channel != null || _closed) return;
    // IOWebSocketChannel.connect supports the Authorization header Deepgram
    // requires (`Token <key>`); the generic WebSocketChannel.connect does not.
    final channel = IOWebSocketChannel.connect(
      _uri,
      headers: {'Authorization': 'Token $apiKey'},
    );
    _channel = channel;
    _sub = channel.stream.listen(
      _onMessage,
      onError: (Object e) {
        _emit(SttEvent(SttEventKind.error, e.toString()));
      },
      onDone: () {
        _emit(const SttEvent(SttEventKind.closed));
        _channel = null;
      },
    );
    // Surface handshake failures to the caller instead of failing silently
    // after `start()` has already begun streaming mic audio.
    try {
      await channel.ready.timeout(const Duration(seconds: 15));
    } catch (e) {
      // Tear down the half-open socket but keep the provider reusable —
      // `connect()` can be retried on the next session.
      await _sub?.cancel();
      _sub = null;
      try {
        await channel.sink.close(ws_status.normalClosure);
      } catch (_) {}
      _channel = null;
      throw StateError('Deepgram STT connect failed: $e');
    }
  }

  void _emit(SttEvent event) {
    if (!_events.isClosed) _events.add(event);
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
    switch (msg['type']?.toString()) {
      case 'Results':
        final channel = msg['channel'];
        final alternatives =
            channel is Map ? channel['alternatives'] : null;
        if (alternatives is List && alternatives.isNotEmpty) {
          final alt = alternatives.first;
          final transcript =
              alt is Map ? alt['transcript']?.toString() ?? '' : '';
          if (transcript.isNotEmpty) {
            if (msg['is_final'] == true) {
              _emit(SttEvent(SttEventKind.finalTranscript, transcript));
            } else {
              _emit(SttEvent(SttEventKind.interim, transcript));
            }
          }
        }
        if (msg['speech_final'] == true) {
          _emit(const SttEvent(SttEventKind.utteranceEnd));
        }
        return;
      case 'UtteranceEnd':
        _emit(const SttEvent(SttEventKind.utteranceEnd));
        return;
      case 'Error':
        _emit(SttEvent(
          SttEventKind.error,
          msg['message']?.toString() ?? 'Deepgram error',
        ));
        return;
    }
  }

  @override
  void addAudio(Uint8List chunk) {
    final channel = _channel;
    if (channel == null || chunk.isEmpty) return;
    try {
      channel.sink.add(chunk);
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _sub?.cancel();
    _sub = null;
    try {
      await _channel?.sink.close(ws_status.normalClosure);
    } catch (_) {}
    _channel = null;
    if (!_events.isClosed) await _events.close();
  }
}
