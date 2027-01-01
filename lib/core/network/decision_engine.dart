import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../security/key_vault.dart';

/// Hosted decision-model identifiers selectable in Settings → Inference.
/// All are served by NVIDIA NIM's `/v1/systemone` endpoint.
class DecisionModels {
  static const nemotron = 'nvidia/nemotron-3.5-decision-8b';
  static const perplexity = 'perplexity-ai/pplx-decider-v1.3';
  static const perplexityFlash = 'perplexity-ai/pplx-decider-flash-v1.3';

  static const defaultModel = nemotron;

  static const List<({String id, String label})> options = [
    (id: nemotron, label: 'Nemotron 3.5 Decision 8B'),
    (id: perplexity, label: 'Perplexity Decider v1.3'),
    (id: perplexityFlash, label: 'Perplexity Decider Flash v1.3'),
  ];

  static String labelFor(String id) {
    for (final o in options) {
      if (o.id == id) return o.label;
    }
    return id;
  }
}

/// Client for NVIDIA NIM's decision-model endpoint
/// (`POST {base}/v1/systemone`, alias `/v1/decisions`).
///
/// Unlike chat completions, decision models take a text `state` plus named
/// typed `questions` (`noul` yes/no, `choice` categorical, `score` ordered
/// rubric) and return probabilistic answers — ideal for routing,
/// classification, and guardrail checks where a full chat model is overkill.
///
/// All calls are best-effort: any transport/HTTP/parse failure returns null
/// so callers fall back to their local heuristics.
class DecisionEngine {
  static final Logger _log = Logger('DecisionEngine');

  static const String defaultBaseUrl = 'https://integrate.api.nvidia.com/v1';

  final KeyVault keyVault;
  final String baseUrl;
  final http.Client _client;

  DecisionEngine({
    required this.keyVault,
    this.baseUrl = defaultBaseUrl,
    http.Client? client,
  }) : _client = client ?? http.Client();

  /// True when a usable API key is configured (NIM key slot + env fallback).
  Future<bool> get isConfigured async {
    final key = await keyVault.getNvidiaNimApiKey();
    return key != null && key.isNotEmpty;
  }

  /// Sends one decision request. [questions] maps question names to raw
  /// question payloads (`{'type': 'noul'|'choice'|'score', ...}`).
  /// Returns the `answers` map, or null on any failure.
  Future<Map<String, dynamic>?> decide({
    required String state,
    required Map<String, Map<String, Object?>> questions,
  }) async {
    final apiKey = await keyVault.getNvidiaNimApiKey();
    if (apiKey == null || apiKey.isEmpty) return null;
    if (questions.isEmpty) return null;

    final model = await keyVault.getDecisionModel();
    try {
      final response = await _client
          .post(
            Uri.parse('$baseUrl/systemone'),
            headers: {
              'Authorization': 'Bearer $apiKey',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'model': model,
              'state': state,
              'questions': questions,
            }),
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode != 200) {
        _log.fine(
          'Decision request failed: HTTP ${response.statusCode} '
          '${response.body.length > 200 ? response.body.substring(0, 200) : response.body}',
        );
        return null;
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return null;
      final answers = decoded['answers'];
      if (answers is! Map) return null;
      return Map<String, dynamic>.from(answers);
    } catch (e, st) {
      _log.fine('Decision request error', e, st);
      return null;
    }
  }

  /// Yes/no question → probability of "true" in [0, 1], or null.
  Future<double?> noul({
    required String state,
    String? instructions,
    String? trueCriteria,
    String? falseCriteria,
  }) async {
    final question = <String, Object?>{'type': 'noul'};
    if (instructions != null && instructions.isNotEmpty) {
      question['instructions'] = instructions;
    }
    if (trueCriteria != null || falseCriteria != null) {
      question['criteria'] = <String, Object?>{
        if (trueCriteria != null) 'true': trueCriteria,
        if (falseCriteria != null) 'false': falseCriteria,
      };
    }
    final answers = await decide(state: state, questions: {'q': question});
    final answer = answers?['q'];
    if (answer is! Map) return null;
    final p = (answer['noul'] as num?)?.toDouble();
    return (p != null && p >= 0 && p <= 1) ? p : null;
  }

  /// Categorical question → selected option id, or null.
  Future<String?> choice({
    required String state,
    String? instructions,
    required Map<String, String> options,
  }) async {
    if (options.isEmpty) return null;
    final answers = await decide(
      state: state,
      questions: {
        'q': <String, Object?>{
          'type': 'choice',
          if (instructions != null && instructions.isNotEmpty)
            'instructions': instructions,
          'criteria': options,
        },
      },
    );
    final answer = answers?['q'];
    if (answer is! Map) return null;
    final selected = answer['choice']?.toString();
    return (selected != null && options.containsKey(selected))
        ? selected
        : null;
  }

  /// Ordered-score question → expected level index normalized to [0, 1]
  /// (0 = first level, 1 = last level), or null.
  Future<double?> score({
    required String state,
    String? instructions,
    required List<String> levels,
  }) async {
    if (levels.length < 2) return null;
    final answers = await decide(
      state: state,
      questions: {
        'q': <String, Object?>{
          'type': 'score',
          if (instructions != null && instructions.isNotEmpty)
            'instructions': instructions,
          'criteria': levels,
        },
      },
    );
    final answer = answers?['q'];
    if (answer is! Map) return null;
    final raw = (answer['score'] as num?)?.toDouble();
    if (raw == null) return null;
    final normalized = raw / (levels.length - 1);
    return normalized.clamp(0.0, 1.0);
  }

  /// Convenience for task-complexity routing: asks whether [prompt]
  /// requires multi-step planning, tool use, or deep reasoning.
  /// Returns null when the decision model is unavailable or errors.
  Future<bool?> isComplexTask({
    required String prompt,
    int toolCount = 0,
  }) async {
    if (!await isConfigured) return null;
    final state = toolCount > 0
        ? 'User request: $prompt\n\nAvailable tools: $toolCount'
        : 'User request: $prompt';
    final p = await noul(
      state: state,
      instructions:
          'Does this request require multi-step planning, tool use, or '
          'deep reasoning — versus a direct conversational or factual '
          'answer a small model could handle?',
      trueCriteria:
          'Requires planning, multiple tool calls, code execution, or '
          'multi-step reasoning.',
      falseCriteria:
          'Simple question, greeting, or single-step request answerable '
          'directly.',
    );
    if (p == null) return null;
    return p >= 0.6;
  }

  /// Convenience for the shell-command confirmation gate: returns true only
  /// when the decision model is confident ([threshold]) the command is safe
  /// to run without human approval. Null/unavailable → caller keeps the
  /// confirmation requirement.
  Future<bool> shellCommandSafe(String command, {double threshold = 0.8}) async {
    if (!await isConfigured) return false;
    final p = await noul(
      state: 'Tool: run_shell_command\nCommand: $command',
      instructions:
          'Is this shell command safe to execute without human '
          'confirmation? Answer yes only for read-only or clearly '
          'low-impact commands.',
      trueCriteria:
          'Read-only inspection (ls, cat, grep, df, ps, ...) or trivially '
          'reversible low-impact operation.',
      falseCriteria:
          'Writes, deletes, installs, network mutations, privilege '
          'changes, or anything with unclear blast radius.',
    );
    return p != null && p >= threshold;
  }

  void dispose() => _client.close();
}
