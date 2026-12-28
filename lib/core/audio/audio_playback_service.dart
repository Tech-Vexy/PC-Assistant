import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:logging/logging.dart';
import '../../platform/android/android_bridge.dart';

/// Cross-platform low-latency streaming audio playback engine for 24kHz PCM16 audio.
/// On Android: Streams directly to hardware AudioTrack via AssistantForegroundService.
/// On Desktop: Streams to persistent ffplay stdin pipeline with instant barge-in cutoff.
class AudioPlaybackService {
  static final Logger _log = Logger('AudioPlaybackService');
  final AndroidBridge? androidBridge;
  Process? _desktopPlaybackProcess;
  bool _isPlaying = false;

  AudioPlaybackService({this.androidBridge});

  bool get isPlaying => _isPlaying;

  /// Plays a 24kHz 16-bit mono PCM chunk through the device speaker
  Future<void> playChunk(Uint8List pcmBytes) async {
    _isPlaying = true;

    if (Platform.isAndroid && androidBridge != null) {
      await androidBridge!.writeAudioChunk(pcmBytes);
      return;
    }

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      await _writeDesktopPcm(pcmBytes);
    }
  }

  Future<void> _writeDesktopPcm(Uint8List pcmBytes) async {
    try {
      if (_desktopPlaybackProcess == null) {
        await _startDesktopPipeline();
      }
      _desktopPlaybackProcess?.stdin.add(pcmBytes);
    } catch (e, st) {
      _log.warning('Failed to write PCM chunk to ffplay', e, st);
      _desktopPlaybackProcess = null;
    }
  }

  Future<void> _startDesktopPipeline() async {
    try {
      final proc = await Process.start(
        'ffplay',
        [
          '-f',
          's16le',
          '-ar',
          '24000',
          '-ac',
          '1',
          '-nodisp',
          '-autoexit',
          '-',
        ],
        mode: ProcessStartMode.normal,
      );
      // Drain stdout/stderr so pipe buffers cannot stall ffplay.
      proc.stdout.drain<void>();
      proc.stderr
          .transform(utf8.decoder)
          .listen((line) => _log.finer('ffplay: $line'));
      _desktopPlaybackProcess = proc;
    } catch (e, st) {
      _log.warning('ffplay unavailable for desktop audio playback', e, st);
      _desktopPlaybackProcess = null;
    }
  }

  /// Instantly halts playback and flushes hardware audio buffers (for user barge-in / interruption)
  Future<void> flush() async {
    _isPlaying = false;

    if (Platform.isAndroid && androidBridge != null) {
      await androidBridge!.flushAudio();
      return;
    }

    if (_desktopPlaybackProcess != null) {
      try {
        _desktopPlaybackProcess!.kill();
      } catch (e, st) {
        _log.fine('Failed to terminate ffplay process', e, st);
      }
      _desktopPlaybackProcess = null;
    }
  }

  /// Releases resources
  Future<void> dispose() async {
    await flush();
  }
}
