import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../network/cloud_inference_agent.dart';
import '../network/llm_client.dart';

/// Smart distillation gate: determines whether the user's message is
/// substantive enough to warrant an LLM extraction call.
bool _shouldExtract(String userMessage) {
  final norm = userMessage.toLowerCase().trim();

  // Skip meta-memory questions
  final metaPatterns = [
    RegExp(r'what\s+(do\s+you\s+)?know\s+(about\s+)?(me|myself)'),
    RegExp(r'what\s+(do\s+you\s+)?remember'),
    RegExp(r'who\s+am\s+i'),
    RegExp(r'what\s+is\s+my\s+name'),
  ];
  if (metaPatterns.any((p) => p.hasMatch(norm))) return false;

  // Skip forget directives
  if (norm.startsWith('forget') ||
      norm.startsWith('delete') ||
      norm.startsWith("don't remember")) {
    return false;
  }

  final trimmed = norm.replaceAll(RegExp(r'[.,!?;:]'), '');
  const trivial = {
    'hi',
    'hello',
    'hey',
    'thanks',
    'thank you',
    'ok',
    'okay',
    'cool',
    'yes',
    'no',
    'yep',
    'nope',
    'sure',
    'bye',
    'goodbye',
    "let's continue",
    'lets continue',
    'continue',
    'whats up',
    "what's up",
    'good morning',
    'good evening',
    'how are you',
    'who are you',
  };
  if (trivial.contains(trimmed)) return false;

  // Need at least 2 distinctive keywords (3+ chars)
  final words = trimmed
      .split(RegExp(r'\s+'))
      .where((w) => w.length >= 3)
      .toSet();
  return words.length >= 2;
}

/// The LLM extraction system prompt — instructs the model to distill
/// durable third-person facts about the user from a completed exchange.
const _extractionSystemPrompt = '''
You are the memory distillation kernel for a personal on-device AI assistant.
Your sole job: extract durable, long-term facts about the USER from the exchange below.

WHAT TO REMEMBER (durable facts about the USER only):
- Name, profession, location, expertise, affiliations
- Projects and systems they are building (tech stack, decisions, goals)
- Durable preferences and working style (tone, structure, technical biases)
- Life facts: milestones, commitments, plans, constraints, deadlines
- Explicit directives ("Remember that...", "Note that...", "Always...")

STRICT RULES — NEVER REMEMBER:
- Facts about the AI assistant itself
- Conversational actions ("User greeted...", "User asked a question...")
- Transient session states ("User is currently testing...")
- Non-facts or undetermined preferences
- Small talk, trivia, or general code syntax

FORMAT (JSON only, no markdown fences, no extra text):
{"memories": [{"text": "Third-person statement about the user, max 180 chars",
               "category": "preference|location|workflow|project|general",
               "importance": 0.4-0.9}, ...]}

Return at most 2 facts. Return {"memories": []} if nothing qualifies.
''';

/// A single distilled memory fact produced by [MemoryExtractor].
class ExtractedMemory {
  final String text;
  final String category;
  final double importance;

  const ExtractedMemory({
    required this.text,
    this.category = 'general',
    this.importance = 0.6,
  });
}

/// Auto-extraction pipeline: after every completed assistant turn, calls the
/// cloud LLM to distill durable facts about the user.
class MemoryExtractor {
  final CloudInferenceAgent? dartanticAgent;
  final LlmClient? llmClient;

  const MemoryExtractor({this.dartanticAgent, this.llmClient});

  bool get _hasLlm => dartanticAgent != null || llmClient != null;

  /// Distills memories from a completed user/assistant exchange.
  ///
  /// Returns the list of distilled memory facts that were newly written.
  /// Returns empty list if extraction was skipped (trivial turn, no LLM, error).
  Future<List<ExtractedMemory>> extractMemories({
    required String userMessage,
    required String assistantReply,
  }) async {
    if (!_hasLlm) return [];
    if (!_shouldExtract(userMessage)) return [];
    if (assistantReply.trim().isEmpty) return [];

    try {
      final prompt =
          'User said: $userMessage\n\nYou (assistant) replied: $assistantReply';

      var raw = '';
      if (dartanticAgent != null) {
        raw = await dartanticAgent!.sendPrompt(
          prompt: prompt,
          systemPrompt: _extractionSystemPrompt,
          temperature: 0.2,
          preferFastFlash: true,
          responseMimeType: 'application/json',
          agentId: 'memory_extractor',
          agentRole: 'Memory Extractor',
          silentThoughts: true,
        );
      }
      if (raw.trim().isEmpty && llmClient != null) {
        raw = await llmClient!.generateContent(
          prompt: prompt,
          systemInstruction: _extractionSystemPrompt,
          temperature: 0.2,
        );
      }

      return parseExtractionPayload(raw);
    } catch (_) {
      return [];
    }
  }

  /// Categories the extractor may assign; anything else falls back to
  /// 'general' at save time.
  static const Set<String> validCategories = {
    'preference',
    'location',
    'workflow',
    'project',
    'general',
  };

  /// Parses the extractor's JSON payload into [ExtractedMemory] records.
  /// Accepts both the structured form (`{"text", "category", "importance"}`)
  /// and the legacy plain-string form for robustness against models that
  /// ignore the schema.
  @visibleForTesting
  static List<ExtractedMemory> parseExtractionPayload(String raw) {
    final start = raw.indexOf('{');
    final end = raw.lastIndexOf('}');
    if (start == -1 || end <= start) return [];

    try {
      final obj =
          jsonDecode(raw.substring(start, end + 1)) as Map<String, dynamic>;
      final list = obj['memories'];
      if (list is! List) return [];

      final out = <ExtractedMemory>[];
      for (final item in list) {
        if (out.length >= 3) break;
        if (item is String) {
          final text = item.trim();
          if (text.isNotEmpty) out.add(ExtractedMemory(text: text));
        } else if (item is Map) {
          final map = Map<String, dynamic>.from(item);
          final text =
              map['text']?.toString().trim() ??
              map['memory']?.toString().trim() ??
              '';
          if (text.isEmpty) continue;
          var category = map['category']?.toString().toLowerCase() ?? '';
          if (!validCategories.contains(category)) category = 'general';
          final importance = ((map['importance'] as num?)?.toDouble() ?? 0.6)
              .clamp(0.3, 0.95)
              .toDouble();
          out.add(
            ExtractedMemory(
              text: text,
              category: category,
              importance: importance,
            ),
          );
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }
}
