import 'dart:convert';
import 'dart:io';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:http/http.dart' as http;

import '../security/key_vault.dart';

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

/// A resolved BYOK provider ready to be injected into
/// [DartanticFirebaseAgent] via its `byokProvider` parameter.
class ByokSelection {
  final Provider provider;
  final String model;

  const ByokSelection({required this.provider, required this.model});
}

/// Registry + helpers for OpenAI-compatible BYOK providers
/// (OpenRouter, NVIDIA NIM). Handles API-key lookup, live model-catalog
/// fetching from each provider's `/models` endpoint, and construction of
/// Dartantic [OpenAIProvider] instances.
class ByokProviderCatalog {
  static const openRouter = ByokProviderSpec(
    id: 'openrouter',
    displayName: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    envApiKey: 'OPENROUTER_API_KEY',
    fallbackModel: 'openai/gpt-4o-mini',
    extraHeaders: {'X-Title': 'Zen Device Assistant'},
  );

  static const nvidiaNim = ByokProviderSpec(
    id: 'nvidia_nim',
    displayName: 'NVIDIA NIM',
    baseUrl: 'https://integrate.api.nvidia.com/v1',
    envApiKey: 'NVIDIA_API_KEY',
    envApiKeyAlt: 'NIM_API_KEY',
    fallbackModel: 'meta/llama-3.1-70b-instruct',
  );

  static const List<ByokProviderSpec> all = [openRouter, nvidiaNim];

  /// Returns the spec for [id], or null for unknown/disabled providers
  /// ('hybrid', 'firebase_ai', 'google', etc.).
  static ByokProviderSpec? byId(String? id) {
    if (id == null) return null;
    final clean = id.trim().toLowerCase();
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

  /// Builds a Dartantic [OpenAIProvider] bound to [spec]'s endpoint.
  static OpenAIProvider buildProvider(ByokProviderSpec spec, String apiKey) {
    return OpenAIProvider(
      apiKey: apiKey,
      name: spec.id,
      displayName: spec.displayName,
      baseUrl: Uri.parse(spec.baseUrl),
      defaultModelNames: {ModelKind.chat: spec.fallbackModel},
      headers: spec.extraHeaders,
    );
  }

  /// Resolves the currently selected BYOK provider from [KeyVault].
  ///
  /// Returns null when the active provider is the default Gemini cascade
  /// ('hybrid'/unset), or when the provider's API key or model selection
  /// is missing — callers should then fall back to the Gemini paths.
  static Future<ByokSelection?> resolveActive(KeyVault vault) async {
    final providerId = await vault.getActiveProvider();
    final spec = byId(providerId);
    if (spec == null) return null;

    final apiKey = await _apiKeyFor(vault, spec);
    final model = await _modelFor(vault, spec);
    if (apiKey == null || apiKey.isEmpty || model == null || model.isEmpty) {
      return null;
    }
    return ByokSelection(
      provider: buildProvider(spec, apiKey),
      model: model,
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
