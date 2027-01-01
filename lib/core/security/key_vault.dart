import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Secure hardware-backed vault for sensitive credentials and keys.
/// Uses Android Keystore on Android, Windows DPAPI on Windows,
/// and SecretService/Keyring on Linux.
class KeyVault {
  static const _activeProviderKey = 'KEY_ACTIVE_PROVIDER';
  static const _openRouterKey = 'KEY_OPENROUTER_API';
  static const _openRouterModelKey = 'KEY_OPENROUTER_MODEL';
  static const _nvidiaNimKey = 'KEY_NVIDIA_NIM_API';
  static const _nvidiaNimModelKey = 'KEY_NVIDIA_NIM_MODEL';
  static const _floatingButtonEnabledKey = 'KEY_FLOATING_BUTTON_ENABLED';
  static const _dbPassphraseKey = 'KEY_DB_PASSPHRASE';
  static const _pcServerUrlKey = 'KEY_PC_SERVER_URL';
  static const _pcRelayUrlKey = 'KEY_PC_RELAY_URL';
  static const _pcSigningSecretKey = 'KEY_PC_SIGNING_SECRET';
  static const _daemonPairingTokenKey = 'KEY_DAEMON_PAIRING_TOKEN';
  static const _pcBridgeAuthTokenKey = 'KEY_PC_BRIDGE_AUTH_TOKEN';
  static const _pcServerCertFingerprintKey = 'KEY_PC_SERVER_CERT_FP';
  static const _netMeshSeedKey = 'KEY_NETMESH_SEED';
  static const _hotwordEnabledKey = 'KEY_HOTWORD_ENABLED';
  static const _hotwordPhraseKey = 'KEY_HOTWORD_PHRASE';
  static const _voiceThoughtsEnabledKey = 'KEY_VOICE_THOUGHTS_ENABLED';
  static const _assistantUnlockEnabledKey = 'KEY_ASSISTANT_UNLOCK_ENABLED';
  static const _decisionModelKey = 'KEY_DECISION_MODEL';

  final FlutterSecureStorage _storage;

  /// When true, env-variable and --dart-define fallbacks are skipped.
  /// Set this in unit tests to prevent ambient CI env vars (`NVIDIA_API_KEY`)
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

  /// Retrieves or creates the local bridge daemon's pairing token. Companion
  /// devices must present this token (header `X-Zen-Auth-Token`, including
  /// on the WebSocket handshake) to access protected bridge endpoints.
  Future<String> getOrCreateDaemonPairingToken() async {
    var token = await _storage.read(key: _daemonPairingTokenKey);
    if (token == null || token.isEmpty) {
      final random = Random.secure();
      final bytes = List<int>.generate(24, (_) => random.nextInt(256));
      token = base64UrlEncode(bytes).replaceAll('=', '');
      await _storage.write(key: _daemonPairingTokenKey, value: token);
    }
    return token;
  }

  /// Rotates the daemon pairing token (invalidates previously paired clients).
  Future<String> rotateDaemonPairingToken() async {
    await _storage.delete(key: _daemonPairingTokenKey);
    return getOrCreateDaemonPairingToken();
  }

  /// Retrieves or creates the NetMesh identity seed (32-byte Ed25519
  /// seed, hex-encoded). The peer id is stable across restarts so
  /// paired devices keep recognising this node.
  Future<String> getOrCreateNetMeshSeed() async {
    var seed = await _storage.read(key: _netMeshSeedKey);
    if (seed == null || seed.isEmpty) {
      final bytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
      seed = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      await _storage.write(key: _netMeshSeedKey, value: seed);
    }
    return seed;
  }

  /// Saves the pairing token this device presents when acting as a *client*
  /// of a remote PC Assistant host (Android → desktop pairing).
  Future<void> setPcBridgeAuthToken(String token) async {
    await _storage.write(key: _pcBridgeAuthTokenKey, value: token.trim());
  }

  /// Retrieves the stored client-side pairing token for remote hosts.
  Future<String?> getPcBridgeAuthToken() async {
    final val = await _storage.read(key: _pcBridgeAuthTokenKey);
    if (val != null && val.trim().isNotEmpty) return val.trim();
    return null;
  }

  /// Saves the TLS certificate fingerprint (SHA-256 of DER, lowercase hex)
  /// used to pin a manually-configured `https://` PC server whose
  /// certificate is self-signed.
  Future<void> setPcServerCertFingerprint(String fingerprint) async {
    await _storage.write(
      key: _pcServerCertFingerprintKey,
      value: fingerprint.trim().toLowerCase(),
    );
  }

  /// Retrieves the stored certificate fingerprint for the configured
  /// [getPcServerUrl] host, or `null` when unset.
  Future<String?> getPcServerCertFingerprint() async {
    final val = await _storage.read(key: _pcServerCertFingerprintKey);
    if (val != null && val.trim().isNotEmpty) return val.trim().toLowerCase();
    return null;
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
        final env =
            Platform.environment['NVIDIA_API_KEY'] ??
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

  /// Generic per-provider BYOK API key access (`KEY_BYOK_<id>_API`).
  /// Legacy ids (`openrouter`, `nvidia_nim`) delegate to their dedicated
  /// slots so existing stored keys keep working.
  Future<String?> getByokApiKey(String providerId) async {
    switch (providerId) {
      case 'openrouter':
        return getOpenRouterApiKey();
      case 'nvidia_nim':
        return getNvidiaNimApiKey();
      default:
        final val = await _storage.read(key: 'KEY_BYOK_${providerId}_API');
        if (val != null && val.trim().isNotEmpty) return val.trim();
        return null;
    }
  }

  /// Saves a BYOK API key for [providerId] (see [getByokApiKey]).
  Future<void> setByokApiKey(String providerId, String key) async {
    switch (providerId) {
      case 'openrouter':
        await setOpenRouterApiKey(key);
        return;
      case 'nvidia_nim':
        await setNvidiaNimApiKey(key);
        return;
      default:
        await _storage.write(
          key: 'KEY_BYOK_${providerId}_API',
          value: key.trim(),
        );
    }
  }

  /// Generic per-provider model selection (`KEY_BYOK_<id>_MODEL`).
  /// Legacy ids delegate to their dedicated slots.
  Future<String?> getByokModel(String providerId) async {
    switch (providerId) {
      case 'openrouter':
        return getOpenRouterModel();
      case 'nvidia_nim':
        return getNvidiaNimModel();
      default:
        final val = await _storage.read(key: 'KEY_BYOK_${providerId}_MODEL');
        if (val != null && val.trim().isNotEmpty) return val.trim();
        return null;
    }
  }

  /// Saves the selected model for [providerId] (see [getByokModel]).
  Future<void> setByokModel(String providerId, String model) async {
    switch (providerId) {
      case 'openrouter':
        await setOpenRouterModel(model);
        return;
      case 'nvidia_nim':
        await setNvidiaNimModel(model);
        return;
      default:
        await _storage.write(
          key: 'KEY_BYOK_${providerId}_MODEL',
          value: model.trim(),
        );
    }
  }

  /// Saves the active AI model provider
  /// ('nvidia_nim' or 'openrouter'; legacy ids resolve to 'nvidia_nim')
  Future<void> setActiveProvider(String provider) async {
    await _storage.write(key: _activeProviderKey, value: provider.trim());
  }

  /// Retrieves the active AI model provider
  /// ('nvidia_nim' or 'openrouter'; defaults to 'nvidia_nim')
  Future<String> getActiveProvider() async {
    final val = await _storage.read(key: _activeProviderKey);
    if (val != null && val.isNotEmpty) return val;
    if (!skipEnvFallback) {
      try {
        final env =
            Platform.environment['ACTIVE_LLM_PROVIDER'] ??
            Platform.environment['PREFERRED_PROVIDER'];
        if (env != null && env.isNotEmpty) return env;
      } catch (_) {}
      const defineVal = String.fromEnvironment('ACTIVE_LLM_PROVIDER');
      if (defineVal.isNotEmpty) return defineVal;
    }

    return 'nvidia_nim';
  }

  /// Saves whether the Android floating onscreen assistant button is enabled
  Future<void> setFloatingButtonEnabled(bool enabled) async {
    await _storage.write(
      key: _floatingButtonEnabledKey,
      value: enabled ? 'true' : 'false',
    );
  }

  /// Retrieves whether the Android floating onscreen assistant button is
  /// enabled (defaults to false until overlay permission is granted)
  Future<bool> isFloatingButtonEnabled() async {
    final val = await _storage.read(key: _floatingButtonEnabledKey);
    return val == 'true';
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
    final key = await getByokApiKey(provider);
    return key != null && key.isNotEmpty;
  }

  /// Saves whether continuous background hotword detection is enabled
  Future<void> setHotwordEnabled(bool enabled) async {
    await _storage.write(
      key: _hotwordEnabledKey,
      value: enabled ? 'true' : 'false',
    );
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

  /// Saves whether device TTS should voice agent Chain-of-Thought beats
  /// while the cloud model reasons or operates UI.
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

  /// Decision model used for NIM `/v1/systemone` structured decisions
  /// (routing, classification, guardrails). Defaults to Nemotron 3.5
  /// Decision 8B; see `DecisionModels.options` for valid ids.
  Future<String> getDecisionModel() async {
    final val = await _storage.read(key: _decisionModelKey);
    if (val != null && val.trim().isNotEmpty) return val.trim();
    return 'nvidia/nemotron-3.5-decision-8b';
  }

  Future<void> setDecisionModel(String model) async {
    await _storage.write(key: _decisionModelKey, value: model.trim());
  }

  /// Retrieves the per-device enable preference for a sync layer
  /// (`memory`, `notifications`, `clipboard`, `files`). Returns `null` when
  /// unset so layers can apply their own defaults.
  Future<bool?> getSyncLayerEnabled(String layerId) async {
    final val = await _storage.read(key: 'KEY_SYNC_LAYER_$layerId');
    if (val == null || val.isEmpty) return null;
    return val == 'true';
  }

  /// Saves the per-device enable preference for a sync layer.
  Future<void> setSyncLayerEnabled(String layerId, bool enabled) async {
    await _storage.write(
      key: 'KEY_SYNC_LAYER_$layerId',
      value: enabled ? 'true' : 'false',
    );
  }

  /// Retrieves the persisted sync cursor for [layerId] — the last journal
  /// seq (or layer-specific position, e.g. notification archive id) this
  /// device applied from the host. `null` means "no cursor; full resync".
  Future<int?> getSyncCursor(String layerId) async {
    final val = await _storage.read(key: 'KEY_SYNC_CURSOR_$layerId');
    if (val == null || val.isEmpty) return null;
    return int.tryParse(val);
  }

  /// Saves the sync cursor for [layerId] after applying host state/deltas.
  Future<void> setSyncCursor(String layerId, int seq) async {
    await _storage.write(
      key: 'KEY_SYNC_CURSOR_$layerId',
      value: seq.toString(),
    );
  }

  // ── Cloud Voice (BYOK LiveTalk STT/TTS) preferences ───────────────────

  /// STT provider for live voice: 'deepgram' (BYOK default) or 'device'
  /// (on-device SpeechRecognizer fallback).
  Future<String> getVoiceSttProvider() async {
    final val = await _storage.read(key: 'KEY_VOICE_STT_PROVIDER');
    return (val == null || val.isEmpty) ? 'deepgram' : val;
  }

  Future<void> setVoiceSttProvider(String provider) async {
    await _storage.write(key: 'KEY_VOICE_STT_PROVIDER', value: provider.trim());
  }

  /// TTS provider for live voice: 'cartesia' (BYOK default), 'elevenlabs',
  /// 'google_cloud', or 'device' (on-device TTS fallback).
  Future<String> getVoiceTtsProvider() async {
    final val = await _storage.read(key: 'KEY_VOICE_TTS_PROVIDER');
    // 'openai' was removed — migrate stale selections to the default.
    if (val == 'openai') return 'cartesia';
    return (val == null || val.isEmpty) ? 'cartesia' : val;
  }

  Future<void> setVoiceTtsProvider(String provider) async {
    await _storage.write(key: 'KEY_VOICE_TTS_PROVIDER', value: provider.trim());
  }

  /// Voice/model selection for a cloud voice provider, keyed by provider id
  /// ('deepgram', 'cartesia', 'elevenlabs', 'google_cloud'). Empty → provider default.
  Future<String?> getVoiceSetting(String provider, String field) async {
    final val = await _storage.read(key: 'KEY_VOICE_${provider}_$field');
    if (val == null || val.trim().isEmpty) return null;
    return val.trim();
  }

  Future<void> setVoiceSetting(
    String provider,
    String field,
    String value,
  ) async {
    await _storage.write(
      key: 'KEY_VOICE_${provider}_$field',
      value: value.trim(),
    );
  }

  /// Clears all stored credentials
  Future<void> clearAll() async {
    await _storage.deleteAll();
  }

  /// Alias for clearAll()
  Future<void> clearAllKeys() => clearAll();
}
