import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Secure hardware-backed vault for sensitive credentials and keys.
/// Uses Android Keystore on Android, Windows DPAPI on Windows,
/// and SecretService/Keyring on Linux.
class KeyVault {
  static const _geminiKey = 'KEY_GEMINI_API';
  static const _geminiModelKey = 'KEY_GEMINI_MODEL';
  static const _geminiAgentModelKey = 'KEY_GEMINI_AGENT_MODEL';
  static const _geminiFlashModelKey = 'KEY_GEMINI_FLASH_MODEL';
  static const _hybridInferenceModeKey = 'KEY_HYBRID_INFERENCE_MODE';
  static const _geminiEndpointKey = 'KEY_GEMINI_ENDPOINT';
  static const _activeProviderKey = 'KEY_ACTIVE_PROVIDER';
  static const _openRouterKey = 'KEY_OPENROUTER_API';
  static const _openRouterModelKey = 'KEY_OPENROUTER_MODEL';
  static const _nvidiaNimKey = 'KEY_NVIDIA_NIM_API';
  static const _nvidiaNimModelKey = 'KEY_NVIDIA_NIM_MODEL';
  static const _firebaseVertexLocationKey = 'KEY_FIREBASE_VERTEX_LOCATION';
  static const _dbPassphraseKey = 'KEY_DB_PASSPHRASE';
  static const _pcServerUrlKey = 'KEY_PC_SERVER_URL';
  static const _pcRelayUrlKey = 'KEY_PC_RELAY_URL';
  static const _pcSigningSecretKey = 'KEY_PC_SIGNING_SECRET';
  static const _hotwordEnabledKey = 'KEY_HOTWORD_ENABLED';
  static const _hotwordPhraseKey = 'KEY_HOTWORD_PHRASE';
  static const _voiceThoughtsEnabledKey = 'KEY_VOICE_THOUGHTS_ENABLED';
  static const _assistantUnlockEnabledKey = 'KEY_ASSISTANT_UNLOCK_ENABLED';

  final FlutterSecureStorage _storage;

  /// When true, env-variable and --dart-define fallbacks are skipped.
  /// Set this in unit tests to prevent ambient CI env vars (`GEMINI_API_KEY`)
  /// from leaking into `hasRequiredKeys()` assertions.
  final bool skipEnvFallback;

  KeyVault({FlutterSecureStorage? storage, this.skipEnvFallback = false})
      : _storage = storage ?? const FlutterSecureStorage();

  /// Saves the PC Assistant Server URL (e.g. http://localhost:3000 or LAN IP)
  Future<void> setPcServerUrl(String url) async {
    await _storage.write(key: _pcServerUrlKey, value: url.trim());
  }

  /// Retrieves the PC Assistant Server URL (default http://127.0.0.1:3000)
  Future<String> getPcServerUrl() async {
    final custom = await _storage.read(key: _pcServerUrlKey);
    if (custom != null && custom.isNotEmpty) {
      return custom;
    }
    return 'http://127.0.0.1:3000';
  }

  /// Saves an optional off-LAN WebSocket Relay URL (e.g. wss://relay.example/ws)
  Future<void> setPcRelayUrl(String url) async {
    await _storage.write(key: _pcRelayUrlKey, value: url.trim());
  }

  /// Retrieves the optional off-LAN WebSocket Relay URL
  Future<String?> getPcRelayUrl() async {
    final custom = await _storage.read(key: _pcRelayUrlKey);
    if (custom != null && custom.trim().isNotEmpty) {
      return custom.trim();
    }
    return null;
  }

  /// Retrieves or creates a 256-bit HMAC-SHA256 signing key for E2E-signed
  /// off-LAN PC Bridge relay envelopes.
  Future<String> getOrCreatePcBridgeSigningSecret() async {
    var secret = await _storage.read(key: _pcSigningSecretKey);
    if (secret == null || secret.isEmpty) {
      final random = Random.secure();
      final bytes = List<int>.generate(32, (_) => random.nextInt(256));
      secret = sha256.convert(bytes).toString();
      await _storage.write(key: _pcSigningSecretKey, value: secret);
    }
    return secret;
  }

  /// Saves the Google Gemini API Key
  Future<void> setGeminiApiKey(String key) async {
    await _storage.write(key: _geminiKey, value: key.trim());
  }

  /// Retrieves the Google Gemini API Key
  Future<String?> getGeminiApiKey() async {
    final stored = await _storage.read(key: _geminiKey);
    if (stored != null && stored.isNotEmpty) {
      return stored;
    }
    if (!skipEnvFallback) {
      try {
        final env = Platform.environment['GEMINI_API_KEY'];
        if (env != null && env.isNotEmpty) {
          return env;
        }
      } catch (_) {}
      const defineVal = String.fromEnvironment('GEMINI_API_KEY');
      if (defineVal.isNotEmpty) {
        return defineVal;
      }
    }
    return null;
  }

  /// Saves the Gemini Live Model identifier (default: gemini-3.8-live)
  Future<void> setGeminiModel(String model) async {
    await _storage.write(key: _geminiModelKey, value: model.trim());
  }

  /// Retrieves the Gemini Live Model identifier (default: gemini-3.8-live)
  Future<String> getGeminiModel() async {
    final custom = await _storage.read(key: _geminiModelKey);
    if (custom != null && custom.isNotEmpty) {
      final lower = custom.trim().toLowerCase();
      if (lower.startsWith('gemini-1.') || lower.startsWith('gemini-2.')) {
        return 'gemini-3.8-live';
      }
      return custom;
    }
    return 'gemini-3.8-live';
  }

  /// Saves the primary Gemini 4 Agentic Model identifier
  /// (default: gemini-4-hydrogen)
  Future<void> setGeminiAgentModel(String model) async {
    await _storage.write(key: _geminiAgentModelKey, value: model.trim());
  }

  /// Retrieves the primary Gemini 4 Agentic Model identifier
  /// (default: gemini-4-hydrogen). Automatically upgrades deprecated 2.x IDs.
  Future<String> getGeminiAgentModel() async {
    final custom = await _storage.read(key: _geminiAgentModelKey);
    if (custom != null && custom.isNotEmpty) {
      final lower = custom.trim().toLowerCase();
      if (lower.startsWith('gemini-1.') || lower.startsWith('gemini-2.')) {
        return 'gemini-4-hydrogen';
      }
      return custom;
    }
    return 'gemini-4-hydrogen';
  }

  /// Saves the Gemini Flash Model identifier for fast Hybrid Inference
  /// (default: gemini-3.8-flash)
  Future<void> setGeminiFlashModel(String model) async {
    await _storage.write(key: _geminiFlashModelKey, value: model.trim());
  }

  /// Retrieves the Gemini Flash Model identifier (default: gemini-3.8-flash).
  /// Automatically upgrades deprecated 2.x IDs.
  Future<String> getGeminiFlashModel() async {
    final custom = await _storage.read(key: _geminiFlashModelKey);
    if (custom != null && custom.isNotEmpty) {
      final lower = custom.trim().toLowerCase();
      if (lower.startsWith('gemini-1.') || lower.startsWith('gemini-2.')) {
        return 'gemini-3.8-flash';
      }
      return custom;
    }
    return 'gemini-3.8-flash';
  }

  /// Saves the Hybrid Inference mode (`prefer_on_device`, `prefer_in_cloud`,
  /// `only_on_device`, `only_in_cloud`).
  Future<void> setHybridInferenceMode(String mode) async {
    await _storage.write(key: _hybridInferenceModeKey, value: mode.trim());
  }

  /// Retrieves the Hybrid Inference mode (default: `prefer_on_device` so
  /// Gemini Nano is preferred on-device when available).
  Future<String> getHybridInferenceMode() async {
    final custom = await _storage.read(key: _hybridInferenceModeKey);
    if (custom != null && custom.isNotEmpty) {
      return custom;
    }
    return 'prefer_on_device';
  }

  /// Saves the Gemini serverless inference endpoint / host
  Future<void> setGeminiEndpoint(String endpoint) async {
    await _storage.write(key: _geminiEndpointKey, value: endpoint.trim());
  }

  /// Retrieves the Gemini serverless inference endpoint / host
  /// (defaults to generativelanguage.googleapis.com)
  Future<String> getGeminiEndpoint() async {
    final custom = await _storage.read(key: _geminiEndpointKey);
    if (custom != null && custom.isNotEmpty) {
      return custom;
    }
    try {
      final env = Platform.environment['GEMINI_ENDPOINT'];
      if (env != null && env.isNotEmpty) return env;
    } catch (_) {}
    const defineVal = String.fromEnvironment('GEMINI_ENDPOINT');
    if (defineVal.isNotEmpty) return defineVal;
    return 'generativelanguage.googleapis.com';
  }

  /// Saves the OpenRouter BYOK API key
  Future<void> setOpenRouterApiKey(String key) async {
    await _storage.write(key: _openRouterKey, value: key.trim());
  }

  /// Retrieves the OpenRouter BYOK API key (env fallback: OPENROUTER_API_KEY)
  Future<String?> getOpenRouterApiKey() async {
    final stored = await _storage.read(key: _openRouterKey);
    if (stored != null && stored.isNotEmpty) {
      return stored;
    }
    if (!skipEnvFallback) {
      try {
        final env = Platform.environment['OPENROUTER_API_KEY'];
        if (env != null && env.isNotEmpty) {
          return env;
        }
      } catch (_) {}
      const defineVal = String.fromEnvironment('OPENROUTER_API_KEY');
      if (defineVal.isNotEmpty) {
        return defineVal;
      }
    }
    return null;
  }

  /// Saves the selected OpenRouter model ID (e.g. 'deepseek/deepseek-chat')
  Future<void> setOpenRouterModel(String model) async {
    await _storage.write(key: _openRouterModelKey, value: model.trim());
  }

  /// Retrieves the selected OpenRouter model ID (null when unselected)
  Future<String?> getOpenRouterModel() async {
    final val = await _storage.read(key: _openRouterModelKey);
    if (val != null && val.trim().isNotEmpty) return val.trim();
    return null;
  }

  /// Saves the NVIDIA NIM BYOK API key
  Future<void> setNvidiaNimApiKey(String key) async {
    await _storage.write(key: _nvidiaNimKey, value: key.trim());
  }

  /// Retrieves the NVIDIA NIM BYOK API key
  /// (env fallbacks: NVIDIA_API_KEY, NIM_API_KEY)
  Future<String?> getNvidiaNimApiKey() async {
    final stored = await _storage.read(key: _nvidiaNimKey);
    if (stored != null && stored.isNotEmpty) {
      return stored;
    }
    if (!skipEnvFallback) {
      try {
        final env = Platform.environment['NVIDIA_API_KEY'] ??
            Platform.environment['NIM_API_KEY'];
        if (env != null && env.isNotEmpty) {
          return env;
        }
      } catch (_) {}
      const defineVal = String.fromEnvironment('NVIDIA_API_KEY');
      if (defineVal.isNotEmpty) {
        return defineVal;
      }
      const defineAlt = String.fromEnvironment('NIM_API_KEY');
      if (defineAlt.isNotEmpty) {
        return defineAlt;
      }
    }
    return null;
  }

  /// Saves the selected NVIDIA NIM model ID (e.g. 'meta/llama-3.1-70b-instruct')
  Future<void> setNvidiaNimModel(String model) async {
    await _storage.write(key: _nvidiaNimModelKey, value: model.trim());
  }

  /// Retrieves the selected NVIDIA NIM model ID (null when unselected)
  Future<String?> getNvidiaNimModel() async {
    final val = await _storage.read(key: _nvidiaNimModelKey);
    if (val != null && val.trim().isNotEmpty) return val.trim();
    return null;
  }

  /// Saves the Vertex AI location used for Firebase AI Logic Live/REST
  /// calls (e.g. 'us-central1'). Empty string selects the default
  /// Google AI backend instead of Vertex AI.
  Future<void> setFirebaseVertexLocation(String location) async {
    await _storage.write(
      key: _firebaseVertexLocationKey,
      value: location.trim(),
    );
  }

  /// Retrieves the configured Vertex AI location (null/empty = Google AI
  /// backend). Env fallback: FIREBASE_VERTEX_LOCATION.
  Future<String?> getFirebaseVertexLocation() async {
    final val = await _storage.read(key: _firebaseVertexLocationKey);
    if (val != null && val.trim().isNotEmpty) return val.trim();
    if (!skipEnvFallback) {
      try {
        final env = Platform.environment['FIREBASE_VERTEX_LOCATION'];
        if (env != null && env.isNotEmpty) return env;
      } catch (_) {}
      const defineVal = String.fromEnvironment('FIREBASE_VERTEX_LOCATION');
      if (defineVal.isNotEmpty) return defineVal;
    }
    return null;
  }

  /// Saves the active AI model provider
  /// ('hybrid', 'firebase_ai', 'google', 'openrouter', or 'nvidia_nim')
  Future<void> setActiveProvider(String provider) async {
    await _storage.write(key: _activeProviderKey, value: provider.trim());
  }

  /// Retrieves the active AI model provider
  /// ('hybrid', 'firebase_ai', 'google', 'openrouter', or 'nvidia_nim';
  /// defaults to 'hybrid')
  Future<String> getActiveProvider() async {
    final val = await _storage.read(key: _activeProviderKey);
    if (val != null && val.isNotEmpty) return val;
    try {
      final env = Platform.environment['ACTIVE_LLM_PROVIDER'] ??
          Platform.environment['PREFERRED_PROVIDER'];
      if (env != null && env.isNotEmpty) return env;
    } catch (_) {}
    const defineVal = String.fromEnvironment('ACTIVE_LLM_PROVIDER');
    if (defineVal.isNotEmpty) return defineVal;

    return 'hybrid';
  }

  /// Retrieves or generates a persistent 256-bit passphrase for local DB encryption
  Future<String> getOrCreateDatabasePassphrase() async {
    var pass = await _storage.read(key: _dbPassphraseKey);
    if (pass == null || pass.isEmpty) {
      final random = Random.secure();
      final bytes = List<int>.generate(32, (_) => random.nextInt(256));
      pass = sha256.convert(bytes).toString();
      await _storage.write(key: _dbPassphraseKey, value: pass);
    }
    return pass;
  }

  /// Checks if the selected provider's credentials are configured.
  Future<bool> hasRequiredKeys() async {
    final provider = await getActiveProvider();
    final gemini = await getGeminiApiKey();

    if (provider == 'google') {
      return gemini != null && gemini.isNotEmpty;
    }

    if (provider == 'openrouter') {
      final key = await getOpenRouterApiKey();
      final model = await getOpenRouterModel();
      return key != null && key.isNotEmpty && model != null && model.isNotEmpty;
    }

    if (provider == 'nvidia_nim') {
      final key = await getNvidiaNimApiKey();
      final model = await getNvidiaNimModel();
      return key != null && key.isNotEmpty && model != null && model.isNotEmpty;
    }

    var firebaseReady = false;
    try {
      firebaseReady = Firebase.apps.isNotEmpty;
    } catch (_) {}
    return firebaseReady || (gemini != null && gemini.isNotEmpty);
  }

  /// Saves whether continuous background hotword detection is enabled
  Future<void> setHotwordEnabled(bool enabled) async {
    await _storage.write(
        key: _hotwordEnabledKey, value: enabled ? 'true' : 'false');
  }

  /// Retrieves whether continuous background hotword detection is enabled (default false)
  Future<bool> isHotwordEnabled() async {
    final val = await _storage.read(key: _hotwordEnabledKey);
    return val == 'true';
  }

  /// Saves the custom primary hotword wake phrase (e.g. "hey assistant")
  Future<void> setCustomHotword(String phrase) async {
    await _storage.write(key: _hotwordPhraseKey, value: phrase.trim());
  }

  /// Retrieves the custom primary hotword wake phrase (default: "hey assistant")
  Future<String> getCustomHotword() async {
    final val = await _storage.read(key: _hotwordPhraseKey);
    if (val != null && val.isNotEmpty) return val;
    return 'hey assistant';
  }

  /// Saves whether Gemini Live should voice agent Chain-of-Thought beats
  /// while `gemini-4-hydrogen` / `gemini-3.8-flash` reason or operate UI.
  Future<void> setVoiceThoughtsEnabled(bool enabled) async {
    await _storage.write(
      key: _voiceThoughtsEnabledKey,
      value: enabled ? 'true' : 'false',
    );
  }

  /// Retrieves whether audible Chain-of-Thought narration is enabled
  /// (defaults to `true`).
  Future<bool> isVoiceThoughtsEnabled() async {
    final val = await _storage.read(key: _voiceThoughtsEnabledKey);
    if (val == null || val.isEmpty) return true;
    return val == 'true';
  }

  /// Saves whether assistant-initiated OS Keyguard unlock prompts are allowed.
  Future<void> setAssistantUnlockEnabled(bool enabled) async {
    await _storage.write(
      key: _assistantUnlockEnabledKey,
      value: enabled ? 'true' : 'false',
    );
  }

  /// Retrieves whether assistant-initiated OS Keyguard unlock prompts are
  /// allowed (defaults to `true`, still gated by OS Biometric/Extend Unlock).
  Future<bool> isAssistantUnlockEnabled() async {
    final val = await _storage.read(key: _assistantUnlockEnabledKey);
    if (val == null || val.isEmpty) return true;
    return val == 'true';
  }

  /// Clears all stored credentials
  Future<void> clearAll() async {
    await _storage.deleteAll();
  }

  /// Alias for clearAll()
  Future<void> clearAllKeys() => clearAll();
}
