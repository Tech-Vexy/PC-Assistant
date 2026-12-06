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

  /// Model used when the caller does not specify one explicitly.
  final String fallbackModel;

  /// Optional extra headers (e.g. OpenRouter attribution).
  final Map<String, String> extraHeaders;

  const ByokProviderSpec({
    required this.id,
    required this.displayName,
    required this.baseUrl,
    required this.envApiKey,
    this.envApiKeyAlt,
    required this.fallbackModel,
    this.extraHeaders = const {},
  });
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
    fallbackModel: 'meta/llama-3.3-70b-instruct',
  );

  static const openRouter = ByokProviderSpec(
    id: 'openrouter',
    displayName: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    envApiKey: 'OPENROUTER_API_KEY',
    fallbackModel: 'openai/gpt-4o-mini',
    extraHeaders: {'X-Title': 'Zen Device Assistant'},
  );

  /// NVIDIA NIM is the default inference provider. OpenRouter remains
  /// available as an alternative BYOK provider.
  static const List<ByokProviderSpec> all = [nvidiaNim, openRouter];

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
      res = await http.get(
        uri,
        headers: {
          'Authorization': 'Bearer $apiKey',
          'Accept': 'application/json',
          ...spec.extraHeaders,
        },
      ).timeout(const Duration(seconds: 20));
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

    final ids = data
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
      fastModel: spec.fallbackModel,
      extraHeaders: spec.extraHeaders,
    );
  }

  /// Looks up the stored API key for [spec], falling back to environment.
  static Future<String?> _apiKeyFor(
      KeyVault vault, ByokProviderSpec spec) async {
    switch (spec.id) {
      case 'openrouter':
        return vault.getOpenRouterApiKey();
      case 'nvidia_nim':
        return vault.getNvidiaNimApiKey();
      default:
        return null;
    }
  }

  static Future<String?> _modelFor(
      KeyVault vault, ByokProviderSpec spec) async {
    switch (spec.id) {
      case 'openrouter':
        return vault.getOpenRouterModel();
      case 'nvidia_nim':
        return vault.getNvidiaNimModel();
      default:
        return null;
    }
  }
}

class ByokCatalogException implements Exception {
  final String message;
  const ByokCatalogException(this.message);

  @override
  String toString() => 'ByokCatalogException: $message';
}
