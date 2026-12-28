import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartantic_ai/dartantic_ai.dart';
import 'package:http/http.dart' as http;

/// Incremental chunk yielded by [LlmClient.streamGenerateContent].
///
/// Mirrors the shape previously produced by the Gemini SSE parser so callers
/// can consume `textDelta` / `functionCall` uniformly across providers.
class LlmStreamChunk {
  final String? textDelta;
  final String? thoughtDelta;
  final Map<String, dynamic>? functionCall;

  const LlmStreamChunk({
    this.textDelta,
    this.thoughtDelta,
    this.functionCall,
  });
}

/// OpenAI-compatible chat-completions client used as the default cloud
/// inference transport (NVIDIA NIM `integrate.api.nvidia.com`, OpenRouter,
/// or any `/chat/completions` endpoint).
///
/// Exposes the same `generateContent` / `streamGenerateContent` surface the
/// codebase previously consumed from `GeminiLiveClient`, including Gemini
/// style `{name, description, parameters}` tool declarations which are
/// translated into OpenAI `tools` function declarations.
class LlmClient {
  /// Canonical provider id this client is bound to ('nvidia_nim', ...).
  final String providerId;

  /// Human-readable provider label for logs and UI.
  final String displayName;

  /// OpenAI-compatible API base URL (no trailing slash).
  final String baseUrl;

  /// Bearer API key.
  final String apiKey;

  /// Primary chat model identifier (e.g. 'nvidia/nemotron-3-ultra-550b-a55b').
  final String model;

  /// Optional fast/tier model used for lightweight turns. Falls back to
  /// [model] when unset.
  final String? fastModel;

  /// Ordered fallback model ids tried after [model] (and any resolved
  /// override) when a request fails. Provider-level catalog, e.g. the NIM
  /// model list.
  final List<String> modelFallbacks;

  /// Extra headers merged into every request (e.g. provider attribution).
  final Map<String, String> extraHeaders;

  final http.Client? _httpClient;
  Provider? _dartanticProvider;

  LlmClient({
    required this.apiKey,
    required this.baseUrl,
    required this.model,
    this.providerId = 'openai_compatible',
    this.displayName = 'LLM',
    this.fastModel,
    this.modelFallbacks = const [],
    this.extraHeaders = const {},
    http.Client? httpClient,
  }) : _httpClient = httpClient;

  /// Fast-tier model when configured, otherwise the primary [model].
  String get effectiveFastModel =>
      (fastModel != null && fastModel!.trim().isNotEmpty)
          ? fastModel!.trim()
          : model;

  /// A Dartantic [OpenAIProvider] bound to this client's endpoint, for use
  /// with `Agent.forProvider` inside [CloudInferenceAgent].
  Provider get dartanticProvider => _dartanticProvider ??= OpenAIProvider(
        apiKey: apiKey,
        name: providerId,
        displayName: displayName,
        baseUrl: Uri.parse(baseUrl),
        defaultModelNames: {ModelKind.chat: model},
      );

  Uri get _chatCompletionsUri =>
      Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/chat/completions');

  /// Resolves the effective model id. Legacy `gemini-*` identifiers map to the
  /// configured primary model on non-Gemini providers; empty overrides map to
  /// [model]; `models/` prefixes are stripped; anything else is treated as an
  /// explicit provider model id.
  String resolveModel([String? modelOverride]) {
    final raw = (modelOverride ?? '').trim();
    if (raw.isEmpty) return model;
    final lower = raw.toLowerCase();
    final isLegacyGeminiOverride =
        lower.startsWith('gemini-') || lower.startsWith('models/gemini-');
    if (isLegacyGeminiOverride && providerId != 'google_gemini') {
      return model;
    }
    return raw.startsWith('models/') ? raw.substring(7) : raw;
  }

  /// Ordered, de-duplicated list of model ids to attempt for a request:
  /// the resolved primary/override model first, then each entry of
  /// [modelFallbacks] not already present.
  List<String> modelCandidates([String? modelOverride]) {
    final primary = resolveModel(modelOverride);
    final candidates = <String>[primary];
    for (final raw in modelFallbacks) {
      final id = raw.trim();
      if (id.isNotEmpty && !candidates.contains(id)) {
        candidates.add(id);
      }
    }
    return candidates;
  }

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'Bearer $apiKey',
        ...extraHeaders,
      };

  /// Builds the OpenAI `messages` array, including an inline base64 image
  /// part when [imageBytes] is provided.
  List<Map<String, dynamic>> _buildMessages({
    required String prompt,
    String? systemInstruction,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
  }) {
    return [
      if (systemInstruction != null && systemInstruction.trim().isNotEmpty)
        {'role': 'system', 'content': systemInstruction.trim()},
      {
        'role': 'user',
        'content': [
          if (imageBytes != null && imageBytes.isNotEmpty)
            {
              'type': 'image_url',
              'image_url': {
                'url': 'data:$imageMimeType;base64,${base64Encode(imageBytes)}',
              },
            },
          {'type': 'text', 'text': prompt},
        ],
      },
    ];
  }

  /// Translates Gemini-style function declarations
  /// (`{name, description, parameters}`) into OpenAI `tools` entries.
  List<Map<String, dynamic>>? _buildTools(
      List<Map<String, dynamic>>? toolDeclarations) {
    if (toolDeclarations == null || toolDeclarations.isEmpty) return null;
    final tools = <Map<String, dynamic>>[];
    for (final decl in toolDeclarations) {
      final name = decl['name']?.toString() ?? '';
      if (name.isEmpty) continue;
      tools.add({
        'type': 'function',
        'function': {
          'name': name,
          'description': decl['description']?.toString() ?? name,
          'parameters': decl['parameters'] is Map
              ? decl['parameters']
              : const {'type': 'object', 'properties': <String, dynamic>{}},
        },
      });
    }
    return tools.isEmpty ? null : tools;
  }

  Map<String, dynamic> _buildRequestBody({
    required String prompt,
    String? systemInstruction,
    List<Map<String, dynamic>>? toolDeclarations,
    required double temperature,
    required String modelId,
    String? responseMimeType,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    bool stream = false,
  }) {
    final tools = _buildTools(toolDeclarations);
    final wantsJson = responseMimeType != null &&
        responseMimeType.contains('json') &&
        tools == null;
    return {
      'model': modelId,
      'messages': _buildMessages(
        prompt: prompt,
        systemInstruction: systemInstruction,
        imageBytes: imageBytes,
        imageMimeType: imageMimeType,
      ),
      'temperature': temperature,
      'stream': stream,
      if (tools != null) ...{
        'tools': tools,
        'tool_choice': 'auto',
      },
      if (wantsJson) 'response_format': {'type': 'json_object'},
    };
  }

  /// Non-streaming chat completion. Returns the assistant text, or a JSON
  /// `{"action":"tool_call","tool":...,"args":{...}}` string when the model
  /// elects to call a function — matching the legacy Gemini REST contract.
  Future<String> generateContent({
    required String prompt,
    String? systemInstruction,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.7,
    String? modelOverride,
    String? thinkingLevel,
    String? responseMimeType,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    http.Client? httpClient,
  }) async {
    final client = httpClient ?? _httpClient ?? http.Client();
    try {
      Object? lastError;
      for (final candidate in modelCandidates(modelOverride)) {
        try {
          final response = await client
              .post(
                _chatCompletionsUri,
                headers: _headers,
                body: jsonEncode(_buildRequestBody(
                  prompt: prompt,
                  systemInstruction: systemInstruction,
                  toolDeclarations: toolDeclarations,
                  temperature: temperature,
                  modelId: candidate,
                  responseMimeType: responseMimeType,
                  imageBytes: imageBytes,
                  imageMimeType: imageMimeType,
                )),
              )
              .timeout(const Duration(seconds: 90));

          if (response.statusCode < 200 || response.statusCode >= 300) {
            lastError = StateError(
              'LLM inference ($candidate) failed '
              '(${response.statusCode}): ${response.body}',
            );
            continue;
          }

          final data = jsonDecode(response.body) as Map<String, dynamic>;
          final choices = data['choices'] as List<dynamic>?;
          if (choices == null || choices.isEmpty) return '';
          final message = choices.first['message'] as Map<String, dynamic>?;
          if (message == null) return '';

          final toolCalls = message['tool_calls'] as List<dynamic>?;
          if (toolCalls != null && toolCalls.isNotEmpty) {
            final first = toolCalls.first as Map<String, dynamic>;
            final fn = first['function'] as Map<String, dynamic>? ?? {};
            final argsRaw = fn['arguments'];
            Map<String, dynamic> args = const {};
            if (argsRaw is String && argsRaw.trim().isNotEmpty) {
              try {
                final decoded = jsonDecode(argsRaw);
                if (decoded is Map<String, dynamic>) args = decoded;
              } catch (_) {}
            } else if (argsRaw is Map<String, dynamic>) {
              args = argsRaw;
            }
            return jsonEncode({
              'action': 'tool_call',
              'tool': fn['name']?.toString() ?? '',
              'args': args,
            });
          }

          final content = message['content'];
          if (content is String) return content.trim();
          if (content is List) {
            final buf = StringBuffer();
            for (final part in content) {
              if (part is Map && part['text'] is String) {
                buf.write(part['text']);
              } else if (part is String) {
                buf.write(part);
              }
            }
            return buf.toString().trim();
          }
          return '';
        } catch (e) {
          lastError = e;
        }
      }
      throw lastError ??
          StateError('LLM inference failed: no candidate models.');
    } finally {
      if (httpClient == null && _httpClient == null) {
        client.close();
      }
    }
  }

  /// Streaming chat completion yielding incremental [LlmStreamChunk]s.
  ///
  /// Text deltas surface as `textDelta`; accumulated function calls surface as
  /// a single `functionCall` chunk (`{'action':'tool_call','tool':...,'args':...}`)
  /// once the stream completes, matching the legacy SSE contract.
  Stream<LlmStreamChunk> streamGenerateContent({
    required String prompt,
    String? systemInstruction,
    List<Map<String, dynamic>>? toolDeclarations,
    double temperature = 0.7,
    String? modelOverride,
    String? thinkingLevel,
    bool includeThoughts = true,
    String? responseMimeType,
    Uint8List? imageBytes,
    String imageMimeType = 'image/png',
    http.Client? httpClient,
  }) async* {
    final client = httpClient ?? _httpClient ?? http.Client();
    try {
      // Try each candidate model until one accepts the stream request. Once a
      // 2xx response arrives, mid-stream failures surface as errors on the
      // yielded chunks rather than retrying (partial output can't be replayed).
      http.StreamedResponse? streamed;
      Object? lastError;
      for (final candidate in modelCandidates(modelOverride)) {
        final request = http.Request('POST', _chatCompletionsUri)
          ..headers.addAll({
            'Content-Type': 'application/json',
            'Accept': 'text/event-stream',
            'Authorization': 'Bearer $apiKey',
            ...extraHeaders,
          })
          ..body = jsonEncode(_buildRequestBody(
            prompt: prompt,
            systemInstruction: systemInstruction,
            toolDeclarations: toolDeclarations,
            temperature: temperature,
            modelId: candidate,
            responseMimeType: responseMimeType,
            imageBytes: imageBytes,
            imageMimeType: imageMimeType,
            stream: true,
          ));

        try {
          final res =
              await client.send(request).timeout(const Duration(seconds: 90));
          if (res.statusCode >= 200 && res.statusCode < 300) {
            streamed = res;
            break;
          }
          final errBody = await res.stream.bytesToString();
          lastError = StateError(
            'LLM stream ($candidate) failed '
            '(${res.statusCode}): $errBody',
          );
        } catch (e) {
          lastError = e;
        }
      }
      if (streamed == null) {
        throw lastError ??
            StateError('LLM stream failed: no candidate models.');
      }

      // Accumulate streamed tool_calls keyed by their `index` slot.
      final pendingCalls = <int, _PendingToolCall>{};
      var pendingOrder = <int>[];

      final lines = streamed.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter());

      final boundedLines = lines.timeout(
        const Duration(seconds: 90),
        onTimeout: (sink) {
          sink.addError(
            TimeoutException(
              'LLM stream timed out while waiting for provider data',
              const Duration(seconds: 90),
            ),
          );
        },
      );

      await for (final line in boundedLines) {
        final trimmed = line.trim();
        if (!trimmed.startsWith('data:')) continue;
        final jsonStr = trimmed.substring(5).trim();
        if (jsonStr.isEmpty || jsonStr == '[DONE]') continue;

        final Map<String, dynamic> frame;
        try {
          frame = jsonDecode(jsonStr) as Map<String, dynamic>;
        } catch (_) {
          continue;
        }

        final choices = frame['choices'] as List<dynamic>?;
        if (choices == null || choices.isEmpty) continue;
        final delta = choices.first['delta'] as Map<String, dynamic>?;
        if (delta == null) continue;

        final content = delta['content'];
        if (content is String && content.isNotEmpty) {
          yield LlmStreamChunk(textDelta: content);
        } else if (content is List) {
          final buf = StringBuffer();
          for (final part in content) {
            if (part is Map && part['text'] is String) {
              buf.write(part['text']);
            }
          }
          if (buf.isNotEmpty) {
            yield LlmStreamChunk(textDelta: buf.toString());
          }
        }

        final toolCalls = delta['tool_calls'] as List<dynamic>?;
        if (toolCalls != null) {
          for (final raw in toolCalls) {
            if (raw is! Map<String, dynamic>) continue;
            final idx = (raw['index'] as num?)?.toInt() ?? 0;
            final call = pendingCalls.putIfAbsent(
              idx,
              () => _PendingToolCall()..order = pendingOrder.length,
            );
            if (!pendingOrder.contains(idx)) pendingOrder.add(idx);
            call.id ??= raw['id']?.toString();
            final fn = raw['function'] as Map<String, dynamic>?;
            if (fn != null) {
              final name = fn['name'];
              if (name is String && name.isNotEmpty) call.name = name;
              final args = fn['arguments'];
              if (args is String) call.arguments.write(args);
            }
          }
        }
      }

      if (pendingCalls.isNotEmpty) {
        pendingOrder.sort();
        for (final idx in pendingOrder) {
          final call = pendingCalls[idx]!;
          Map<String, dynamic> args = const {};
          final argsStr = call.arguments.toString().trim();
          if (argsStr.isNotEmpty) {
            try {
              final decoded = jsonDecode(argsStr);
              if (decoded is Map<String, dynamic>) args = decoded;
            } catch (_) {}
          }
          yield LlmStreamChunk(
            functionCall: {
              'action': 'tool_call',
              'tool': call.name ?? '',
              'args': args,
            },
          );
        }
      }
    } finally {
      if (httpClient == null && _httpClient == null) {
        client.close();
      }
    }
  }

  /// Lightweight connectivity probe against `/models`.
  Future<Map<String, dynamic>> testConnection({http.Client? httpClient}) async {
    final client = httpClient ?? _httpClient ?? http.Client();
    final stopwatch = Stopwatch()..start();
    try {
      final uri = Uri.parse(
        '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/models',
      );
      final response = await client
          .get(uri, headers: _headers)
          .timeout(const Duration(seconds: 15));
      stopwatch.stop();
      return {
        'success': response.statusCode >= 200 && response.statusCode < 300,
        'statusCode': response.statusCode,
        'latencyMs': stopwatch.elapsedMilliseconds,
        'model': model,
        'provider': displayName,
        'endpoint': baseUrl,
        'auth': 'API Key',
        if (response.statusCode < 200 || response.statusCode >= 300)
          'error': response.body.length > 300
              ? response.body.substring(0, 300)
              : response.body,
      };
    } catch (e) {
      stopwatch.stop();
      return {
        'success': false,
        'error': e.toString(),
        'latencyMs': stopwatch.elapsedMilliseconds,
      };
    } finally {
      if (httpClient == null && _httpClient == null) {
        client.close();
      }
    }
  }
}

class _PendingToolCall {
  String? id;
  String? name;
  int order = 0;
  final StringBuffer arguments = StringBuffer();
}
