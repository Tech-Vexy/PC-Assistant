import 'dart:io';

import 'package:logging/logging.dart';

import '../security/key_vault.dart';

/// Static metadata + KeyVault/env resolution for the BYOK cloud LiveTalk voice
/// providers (Deepgram STT, Cartesia / ElevenLabs / Google Cloud TTS).
/// API keys reuse the generic BYOK slots (`KEY_BYOK_<id>_API`) with env-var
/// fallbacks unless [KeyVault.skipEnvFallback] is set.
class VoiceProviderSpec {
  /// Canonical id used for BYOK key slots and voice settings.
  final String id;
  final String displayName;

  /// Role: 'stt' or 'tts'.
  final String role;

  /// Default model id when the user hasn't overridden it.
  final String defaultModel;

  /// Default voice id (TTS providers only; empty for STT).
  final String defaultVoice;

  /// Default endpoint URL (overridable via `KEY_VOICE_<id>_base_url`).
  final String defaultBaseUrl;

  /// Environment variables consulted for the API key fallback, in order.
  final List<String> envApiKeys;

  const VoiceProviderSpec({
    required this.id,
    required this.displayName,
    required this.role,
    required this.defaultModel,
    this.defaultVoice = '',
    required this.defaultBaseUrl,
    required this.envApiKeys,
  });
}

class VoiceProviders {
  static final Logger _log = Logger('VoiceProviders');

  static const deepgram = VoiceProviderSpec(
    id: 'deepgram',
    displayName: 'Deepgram',
    role: 'stt',
    defaultModel: 'nova-3',
    defaultBaseUrl: 'wss://api.deepgram.com/v1/listen',
    envApiKeys: ['DEEPGRAM_API_KEY'],
  );

  static const cartesia = VoiceProviderSpec(
    id: 'cartesia',
    displayName: 'Cartesia',
    role: 'tts',
    defaultModel: 'sonic-3',
    // Public Cartesia library voice (docs example) — editable in Settings.
    defaultVoice: '6ccbfb76-1fc6-48f7-b71d-91ac6298247b',
    defaultBaseUrl: 'wss://api.cartesia.ai/tts/websocket',
    envApiKeys: ['CARTESIA_API_KEY'],
  );

  static const elevenLabs = VoiceProviderSpec(
    id: 'elevenlabs',
    displayName: 'ElevenLabs',
    role: 'tts',
    defaultModel: 'eleven_flash_v2_5',
    // "Rachel" — ElevenLabs' most widely used default voice.
    defaultVoice: '21m00Tcm4TlvDq8ikWAM',
    defaultBaseUrl: 'https://api.elevenlabs.io/v1',
    envApiKeys: ['ELEVENLABS_API_KEY', 'XI_API_KEY'],
  );

  static const googleCloud = VoiceProviderSpec(
    id: 'google_cloud',
    displayName: 'Google Cloud TTS',
    role: 'tts',
    // Google has no separate "model" — the voice name carries the engine
    // tier (Standard/WaveNet/Neural2/Chirp3/Studio). Kept for the generic
    // settings card; ignored by the provider.
    defaultModel: 'neural2',
    defaultVoice: 'en-US-Neural2-A',
    defaultBaseUrl: 'https://texttospeech.googleapis.com/v1',
    envApiKeys: ['GOOGLE_TTS_API_KEY', 'GOOGLE_API_KEY'],
  );

  static const List<VoiceProviderSpec> sttProviders = [deepgram];
  static const List<VoiceProviderSpec> ttsProviders = [
    cartesia,
    elevenLabs,
    googleCloud,
  ];
  static const List<VoiceProviderSpec> all = [...sttProviders, ...ttsProviders];

  static VoiceProviderSpec? byId(String? id) {
    final clean = id?.trim().toLowerCase() ?? '';
    for (final spec in all) {
      if (spec.id == clean) return spec;
    }
    return null;
  }

  /// Resolves the effective configuration for [spec]: vault-stored API key
  /// (generic BYOK slot) → env fallback; model/voice/baseUrl from
  /// `KEY_VOICE_<id>_model|voice|base_url` → spec defaults.
  static Future<VoiceProviderConfig?> resolve(
    KeyVault vault,
    VoiceProviderSpec spec,
  ) async {
    var apiKey = await vault.getByokApiKey(spec.id);
    if (!vault.skipEnvFallback) {
      apiKey ??= _envValue(spec.envApiKeys);
    }
    if (apiKey == null || apiKey.isEmpty) return null;

    final model =
        await vault.getVoiceSetting(spec.id, 'model') ?? spec.defaultModel;
    final voice = spec.role == 'tts'
        ? (await vault.getVoiceSetting(spec.id, 'voice') ?? spec.defaultVoice)
        : '';
    final baseUrl =
        await vault.getVoiceSetting(spec.id, 'base_url') ?? spec.defaultBaseUrl;
    return VoiceProviderConfig(
      spec: spec,
      apiKey: apiKey,
      model: model,
      voice: voice,
      baseUrl: baseUrl,
    );
  }

  static String? _envValue(List<String> names) {
    try {
      for (final name in names) {
        final value = Platform.environment[name];
        if (value != null && value.isNotEmpty) return value;
      }
    } catch (e, st) {
      _log.fine('Unable to inspect environment variables for voice key', e, st);
    }
    return null;
  }
}

/// Fully-resolved provider configuration ready to construct a client.
class VoiceProviderConfig {
  final VoiceProviderSpec spec;
  final String apiKey;
  final String model;
  final String voice;
  final String baseUrl;

  const VoiceProviderConfig({
    required this.spec,
    required this.apiKey,
    required this.model,
    required this.voice,
    required this.baseUrl,
  });
}
