import 'dart:async';
import 'dart:typed_data';

/// Transport-agnostic streaming text-to-speech provider (OpenClaw LiveTalk
/// "stt-tts" role). [synthesize] yields 24 kHz PCM16 mono chunks as they are
/// generated so playback can start on the first bytes.
abstract class StreamingTtsProvider {
  /// Synthesizes [text] and streams raw PCM16 mono audio at 24 kHz.
  ///
  /// Implementations may hold a persistent connection (Cartesia contexts) or
  /// open a per-utterance stream (ElevenLabs). The returned stream must close
  /// when synthesis for this utterance completes or fails.
  Stream<Uint8List> synthesize(String text);

  /// Releases provider resources. Safe to call multiple times.
  Future<void> close();
}

/// Splits reply text into speakable chunks at sentence boundaries, packing
/// short sentences together and splitting very long ones. Keeps each chunk
/// under ~[maxChars] so TTS first-byte latency stays low.
List<String> splitSpeechChunks(String text, {int maxChars = 280}) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return const [];

  // Split on sentence-ending punctuation followed by whitespace/capital.
  final sentences = <String>[];
  final buffer = StringBuffer();
  for (var i = 0; i < trimmed.length; i++) {
    buffer.write(trimmed[i]);
    final ch = trimmed[i];
    final isBoundary = ch == '.' || ch == '!' || ch == '?' || ch == '…';
    if (isBoundary) {
      // Consume trailing quotes/brackets with the sentence.
      var j = i + 1;
      while (j < trimmed.length && '"\'”’)]}'.contains(trimmed[j])) {
        buffer.write(trimmed[j]);
        j++;
      }
      final next = j < trimmed.length ? trimmed[j] : '';
      if (j >= trimmed.length || next == ' ' || next == '\n') {
        final s = buffer.toString().trim();
        if (s.isNotEmpty) sentences.add(s);
        buffer.clear();
        i = j - 1;
      }
    }
  }
  final tail = buffer.toString().trim();
  if (tail.isNotEmpty) sentences.add(tail);

  // Pack small sentences, hard-split oversized ones.
  final chunks = <String>[];
  var current = StringBuffer();
  void flush() {
    final s = current.toString().trim();
    if (s.isNotEmpty) chunks.add(s);
    current.clear();
  }

  for (final sentence in sentences) {
    if (sentence.length > maxChars) {
      flush();
      for (var start = 0; start < sentence.length; start += maxChars) {
        chunks.add(
          sentence.substring(
            start,
            start + maxChars > sentence.length
                ? sentence.length
                : start + maxChars,
          ),
        );
      }
      continue;
    }
    if (current.isNotEmpty && current.length + 1 + sentence.length > maxChars) {
      flush();
    }
    if (current.isNotEmpty) current.write(' ');
    current.write(sentence);
  }
  flush();
  return chunks;
}
