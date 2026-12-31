import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../security/key_vault.dart';
import 'llm_client.dart';

/// Describes a Bring-Your-Own-Key cloud provider that speaks the
/// OpenAI-compatible Chat Completions API (`/chat/completions`, `/models`).
class ByokProviderSpec {
  /// Canonical provider id persisted in KeyVault ('openrouter', 'nvidia_nim').
  final String id;

  /// Human-readable label for UI and logs.
  final String displayName;

  /// OpenAI-compatible API base URL (no trailing slash).
  final String baseUrl;

  /// Environment variable consulted for the API key fallback.
  final String envApiKey;

  /// Secondary environment variable also consulted for the API key.
  final String? envApiKeyAlt;

  /// Ordered chat model fallback chain used when the caller does not specify
  /// one explicitly. The first entry is the primary default; subsequent
  /// entries are tried in order when a request fails.
  final List<String> fallbackModels;

  /// Optional fast/tier model used for lightweight turns. Falls back to
  /// [fallbackModels]' first entry when unset.
  final String? fastFallbackModel;

  /// Optional extra headers (e.g. OpenRouter attribution).
  final Map<String, String> extraHeaders;

  /// Optional public model-catalog page for the provider (Settings link).
  final String? modelsCatalogUrl;

  const ByokProviderSpec({
    required this.id,
    required this.displayName,
    required this.baseUrl,
    required this.envApiKey,
    this.envApiKeyAlt,
    required this.fallbackModels,
    this.fastFallbackModel,
    this.extraHeaders = const {},
    this.modelsCatalogUrl,
  });

  /// Primary default model (first entry of [fallbackModels]).
  String get fallbackModel => fallbackModels.first;
}

/// Registry + helpers for OpenAI-compatible BYOK providers
/// (OpenRouter, NVIDIA NIM). Handles API-key lookup, live model-catalog
/// fetching from each provider's `/models` endpoint, and construction of
/// Dartantic [OpenAIProvider] instances.
class ByokProviderCatalog {
  static const nvidiaNim = ByokProviderSpec(
    id: 'nvidia_nim',
    displayName: 'NVIDIA NIM',
    baseUrl: 'https://integrate.api.nvidia.com/v1',
    envApiKey: 'NVIDIA_API_KEY',
    envApiKeyAlt: 'NIM_API_KEY',
    fallbackModels: [
      'nvidia/nemotron-3-ultra-550b-a55b',
      'nvidia/nemotron-3.5-super-vl-120b-a12b',
      'moonshotai/kimi-k3.1-pro',
      'minimaxai/minimax-m3.1-flash',
      'mistralai/mistral-large-4-1t-a52b',
      'z-ai/glm-5.3-flash',
      'google/gemma-3-12b-it',
    ],
    fastFallbackModel: 'z-ai/glm-5.3-flash',
    modelsCatalogUrl: 'https://build.nvidia.com/models',
  );

  static const openRouter = ByokProviderSpec(
    id: 'openrouter',
    displayName: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    envApiKey: 'OPENROUTER_API_KEY',
    // Free-tier (`:free`) models lead the chain; paid models are fallbacks.
    fallbackModels: [
      'deepseek/deepseek-chat-v3-0324:free',
      'meta-llama/llama-3.3-70b-instruct:free',
      'qwen/qwen3-coder:free',
      'google/gemma-3-27b-it:free',
      'openai/gpt-4o-mini',
    ],
    fastFallbackModel: 'meta-llama/llama-3.3-70b-instruct:free',
    extraHeaders: {'X-Title': 'ZenAI'},
    modelsCatalogUrl: 'https://openrouter.ai/models',
  );

  /// Google Gemini via its OpenAI-compatible endpoint (free tier keys from
  /// Google AI Studio — a generous no-cost quota for Flash models).
  static const googleGemini = ByokProviderSpec(
    id: 'google_gemini',
    displayName: 'Google Gemini',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    envApiKey: 'GEMINI_API_KEY',
    envApiKeyAlt: 'GOOGLE_API_KEY',
    fallbackModels: [
      'gemini-2.5-flash',
      'gemini-2.5-flash-lite',
      'gemini-2.0-flash',
    ],
    fastFallbackModel: 'gemini-2.5-flash-lite',
    modelsCatalogUrl: 'https://aistudio.google.com/apikey',
  );

  /// Groq — free tier with very fast Llama/Qwen inference.
  static const groq = ByokProviderSpec(
    id: 'groq',
    displayName: 'Groq',
    baseUrl: 'https://api.groq.com/openai/v1',
    envApiKey: 'GROQ_API_KEY',
    fallbackModels: [
      'openai/gpt-oss-120b',
      'llama-3.3-70b-versatile',
      'qwen/qwen3-32b',
      'llama-3.1-8b-instant',
    ],
    fastFallbackModel: 'llama-3.1-8b-instant',
    modelsCatalogUrl: 'https://console.groq.com/docs/models',
  );

  /// Mistral La Plateforme — free "Experiment" tier.
  static const mistral = ByokProviderSpec(
    id: 'mistral',
    displayName: 'Mistral',
    baseUrl: 'https://api.mistral.ai/v1',
    envApiKey: 'MISTRAL_API_KEY',
    fallbackModels: [
      'mistral-small-latest',
      'mistral-medium-latest',
      'open-mistral-nemo',
    ],
    fastFallbackModel: 'open-mistral-nemo',
    modelsCatalogUrl:
        'https://docs.mistral.ai/getting-started/models/models_overview/',
  );

  /// Cerebras Inference — free tier, extremely fast open-weight models.
  static const cerebras = ByokProviderSpec(
    id: 'cerebras',
    displayName: 'Cerebras',
    baseUrl: 'https://api.cerebras.ai/v1',
    envApiKey: 'CEREBRAS_API_KEY',
    fallbackModels: ['llama-3.3-70b', 'gpt-oss-120b', 'llama3.1-8b'],
    fastFallbackModel: 'llama3.1-8b',
    modelsCatalogUrl: 'https://inference-docs.cerebras.ai/models/overview',
  );

  /// GitHub Models — free inference for GitHub accounts (PAT token).
  static const githubModels = ByokProviderSpec(
    id: 'github_models',
    displayName: 'GitHub Models',
    baseUrl: 'https://models.github.ai/inference',
    envApiKey: 'GITHUB_TOKEN',
    envApiKeyAlt: 'GH_TOKEN',
    fallbackModels: [
      'openai/gpt-4o-mini',
      'openai/gpt-4o',
      'meta/Llama-3.3-70B-Instruct',
      'deepseek/DeepSeek-V3',
    ],
    fastFallbackModel: 'openai/gpt-4o-mini',
    extraHeaders: {'X-GitHub-Api-Version': '2022-11-28'},
    modelsCatalogUrl: 'https://github.com/marketplace/models',
  );

  /// Zhipu Z.ai GLM — GLM-4.5-Flash is permanently free.
  static const zai = ByokProviderSpec(
    id: 'zai',
    displayName: 'Z.ai (GLM)',
    baseUrl: 'https://api.z.ai/api/paas/v4',
    envApiKey: 'ZAI_API_KEY',
    envApiKeyAlt: 'ZHIPU_API_KEY',
    fallbackModels: ['glm-4.5-flash', 'glm-4.5-air', 'glm-4.6'],
    fastFallbackModel: 'glm-4.5-flash',
    modelsCatalogUrl: 'https://docs.z.ai/guides/overview/pricing',
  );

  /// Hugging Face Inference Providers router — OpenAI-compatible, free
  /// monthly credits on HF accounts.
  static const huggingFace = ByokProviderSpec(
    id: 'huggingface',
    displayName: 'Hugging Face',
    baseUrl: 'https://router.huggingface.co/v1',
    envApiKey: 'HF_TOKEN',
    envApiKeyAlt: 'HUGGINGFACE_API_KEY',
    fallbackModels: [
      'meta-llama/Llama-3.3-70B-Instruct',
      'Qwen/Qwen2.5-72B-Instruct',
      'deepseek-ai/DeepSeek-V3',
    ],
    fastFallbackModel: 'meta-llama/Llama-3.3-70B-Instruct',
    modelsCatalogUrl:
        'https://huggingface.co/models?inference_provider=all&sort=trending',
  );

  /// NVIDIA NIM is the default inference provider. The remaining providers
  /// are free/cheap BYOK alternatives speaking the same OpenAI-compatible API.
  static const List<ByokProviderSpec> all = [
    nvidiaNim,
    googleGemini,
    openRouter,
    groq,
    mistral,
    cerebras,
    githubModels,
    zai,
    huggingFace,
  ];

  /// Provider ids that historically meant "the built-in cascade". With the
  /// Gemini cascade removed they resolve to the default NVIDIA NIM provider.
  static const Set<String> legacyCascadeIds = {
    'hybrid',
    'google',
    'firebase_ai',
    'gemini',
  };

  /// Returns the spec for [id]. Legacy cascade ids ('hybrid', 'google',
  /// 'firebase_ai', unset) resolve to [nvidiaNim]; unknown ids return null.
  static ByokProviderSpec? byId(String? id) {
    final clean = id?.trim().toLowerCase() ?? '';
    if (clean.isEmpty || legacyCascadeIds.contains(clean)) {
      return nvidiaNim;
    }
    for (final spec in all) {
      if (spec.id == clean) return spec;
    }
    return null;
  }

  /// Fetches the list of chat model IDs exposed by the provider's
  /// OpenAI-compatible `GET {baseUrl}/models` endpoint.
  ///
  /// Throws [ByokCatalogException] on HTTP or parse failures.
  static Future<List<String>> fetchModels(
    ByokProviderSpec spec,
    String apiKey,
  ) async {
    final uri = Uri.parse('${spec.baseUrl}/models');
    final http.Response res;
    try {
      res = await http
          .get(
            uri,
            headers: {
              'Authorization': 'Bearer $apiKey',
              'Accept': 'application/json',
              ...spec.extraHeaders,
            },
          )
          .timeout(const Duration(seconds: 20));
    } on SocketException catch (e) {
      throw ByokCatalogException('Network error: ${e.message}');
    } on Exception catch (e) {
      throw ByokCatalogException('Request failed: $e');
    }

    if (res.statusCode != 200) {
      throw ByokCatalogException(
        'HTTP ${res.statusCode}: ${res.body.length > 200 ? res.body.substring(0, 200) : res.body}',
      );
    }

    final dynamic decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw const ByokCatalogException('Malformed JSON in /models response.');
    }

    final data = decoded is Map<String, dynamic> ? decoded['data'] : null;
    if (data is! List) {
      throw const ByokCatalogException(
        'Unexpected /models response shape (missing "data" list).',
      );
    }

    final ids =
        data
            .map((m) => m is Map ? m['id']?.toString() ?? '' : '')
            .where((id) => id.isNotEmpty)
            .toList()
          ..sort();

    if (ids.isEmpty) {
      throw const ByokCatalogException('Provider returned no models.');
    }
    return ids;
  }

  /// Resolves the active provider as a raw-HTTP [LlmClient] used by the
  /// REST fallback paths (planning, vision, knowledge synthesis, skills,
  /// memory extraction). Returns null when no API key is configured.
  static Future<LlmClient?> resolveActiveClient(KeyVault vault) async {
    final providerId = await vault.getActiveProvider();
    final spec = byId(providerId);
    if (spec == null) return null;

    final apiKey = await _apiKeyFor(vault, spec);
    if (apiKey == null || apiKey.isEmpty) return null;

    final model = await _modelFor(vault, spec);
    return LlmClient(
      apiKey: apiKey,
      baseUrl: spec.baseUrl,
      model: (model == null || model.isEmpty) ? spec.fallbackModel : model,
      providerId: spec.id,
      displayName: spec.displayName,
      fastModel: spec.fastFallbackModel ?? spec.fallbackModel,
      modelFallbacks: spec.fallbackModels,
      extraHeaders: spec.extraHeaders,
    );
  }

  /// Looks up the stored API key for [spec] (generic per-provider vault
  /// slot, with legacy keys for `openrouter`/`nvidia_nim`), falling back to
  /// the provider's environment variables unless [KeyVault.skipEnvFallback] is
  /// true.
  static Future<String?> _apiKeyFor(
    KeyVault vault,
    ByokProviderSpec spec,
  ) async {
    final stored = await vault.getByokApiKey(spec.id);
    if (stored != null && stored.isNotEmpty) return stored;
    if (vault.skipEnvFallback) return null;
    return _envValue([spec.envApiKey, spec.envApiKeyAlt]);
  }

  static String? _envValue(List<String?> names) {
    try {
      for (final name in names) {
        if (name == null) continue;
        final value = Platform.environment[name];
        if (value != null && value.isNotEmpty) return value;
      }
    } catch (_) {}
    return null;
  }

  static Future<String?> _modelFor(
    KeyVault vault,
    ByokProviderSpec spec,
  ) async {
    return vault.getByokModel(spec.id);
  }
}

class ByokCatalogException implements Exception {
  final String message;
  const ByokCatalogException(this.message);

  @override
  String toString() => 'ByokCatalogException: $message';
}
