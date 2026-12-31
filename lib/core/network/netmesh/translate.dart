// NetMesh — Dart cross-framework translation.
//
// Port of ts/src/translate.ts (which mirrors pkg/translate/translate.go).
// Converts between equivalent shapes in different agent frameworks so
// that a NetMesh envelope carrying one framework's payload can be
// processed by an agent expecting another.
//
// Conformance: test/translate_vectors.json pins every conversion
// byte-for-byte in canonical form — see test/netmesh_conformance_test.dart.

import 'dart:convert';

import 'canonical.dart';

/// Thrown when a conversion cannot be performed (unknown role, etc.).
class ConvertError implements Exception {
  ConvertError(this.from, this.to, this.message);

  final String from;
  final String to;
  final String message;

  @override
  String toString() => 'translate $from -> $to: $message';
}

/// A tool call's arguments as the JSON text the OpenAI shape carries.
///
/// The arguments are a *string* inside the message, so nothing else
/// normalises them: the canonical JSON — sorted keys, no whitespace —
/// is the only form every SDK can produce the same bytes in.
String canonicalArguments(Json? input) {
  if (input == null) return '{}';
  return utf8.decode(canonical(input));
}

Map<String, dynamic> _openaiToAnthropic(Map<String, dynamic> inp) {
  final role = inp['role'] as String? ?? '';
  final content = inp['content'];
  final blocks = <Map<String, dynamic>>[];

  void addText() {
    if (content is String && content.isNotEmpty) {
      blocks.add({'type': 'text', 'text': content});
    }
  }

  String outRole;
  if (role == 'system' || role == 'developer' || role == 'user') {
    // System/developer prompts are surfaced to Anthropic as user turns.
    outRole = 'user';
    addText();
  } else if (role == 'assistant') {
    outRole = 'assistant';
    addText();
    final toolCalls = inp['tool_calls'];
    if (toolCalls is List) {
      for (final tc in toolCalls) {
        if (tc is! Map) continue;
        final fn = tc['function'];
        final fnMap = fn is Map ? fn : const <String, dynamic>{};
        final argsRaw = fnMap['arguments'];
        Json parsed = <String, dynamic>{};
        if (argsRaw is String && argsRaw.isNotEmpty) {
          final decoded = jsonDecode(argsRaw);
          if (decoded is Map) {
            parsed = Map<String, dynamic>.from(decoded);
          }
        }
        blocks.add({
          'type': 'tool_use',
          'id': tc['id'] ?? '',
          'name': fnMap['name'] ?? '',
          'input': parsed,
        });
      }
    }
  } else if (role == 'tool') {
    outRole = 'user';
    blocks.add({
      'type': 'tool_result',
      if (inp['tool_call_id'] != null) 'tool_use_id': inp['tool_call_id'],
      'content': content is String ? content : (content ?? ''),
    });
  } else {
    throw ConvertError('openai', 'anthropic', 'unknown role $role');
  }
  return {'role': outRole, 'content': blocks};
}

/// OpenAI chat message → Anthropic message.
Map<String, dynamic> openAIToAnthropicMessage(Map<String, dynamic> inp) =>
    _openaiToAnthropic(inp);

/// Anthropic message → OpenAI chat messages (one or more: a
/// `tool_result` block becomes its own `tool` role message).
List<Map<String, dynamic>> anthropicToOpenAIMessage(Map<String, dynamic> inp) {
  final role = inp['role'] as String? ?? '';
  if (role != 'user' && role != 'assistant') {
    throw ConvertError('anthropic', 'openai', 'unknown role $role');
  }
  final contentBlocks = inp['content'];
  final blocks = contentBlocks is List ? contentBlocks : const [];

  final first = <String, dynamic>{'role': role};
  var textAccum = '';
  final toolCalls = <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[first];

  for (final b in blocks) {
    if (b is! Map) continue;
    final type = b['type'];
    if (type == 'text') {
      textAccum += b['text'] as String? ?? '';
    } else if (type == 'tool_use') {
      toolCalls.add({
        'id': b['id'] ?? '',
        'type': 'function',
        'function': {
          'name': b['name'] ?? '',
          // The canonical JSON — sorted keys, no whitespace — so
          // every SDK sends the same argument string. The shared
          // translation vectors pin this.
          'arguments': canonicalArguments(
            b['input'] is Map
                ? Map<String, dynamic>.from(b['input'] as Map)
                : b['input'],
          ),
        },
      });
    } else if (type == 'tool_result') {
      final c = b['content'];
      out.add({
        'role': 'tool',
        if (b['tool_use_id'] != null) 'tool_call_id': b['tool_use_id'],
        'content': c is String ? c : jsonEncode(c),
      });
    }
  }
  // The empty fields are left unset: an OpenAI message with no text
  // has no content, and one with no tool calls has no tool_calls.
  if (textAccum.isNotEmpty) first['content'] = textAccum;
  if (toolCalls.isNotEmpty) first['tool_calls'] = toolCalls;
  return out;
}

/// Anthropic message → Google `Content`.
Map<String, dynamic> anthropicToGoogleContent(Map<String, dynamic> inp) {
  final role = inp['role'] as String? ?? '';
  if (role != 'user' && role != 'assistant') {
    throw ConvertError('anthropic', 'google', 'unknown role $role');
  }
  final outRole = role == 'assistant' ? 'model' : role;
  final parts = <Map<String, dynamic>>[];
  final blocks = inp['content'];
  if (blocks is List) {
    for (final b in blocks) {
      if (b is! Map) continue;
      final type = b['type'];
      if (type == 'text') {
        parts.add({'text': b['text'] ?? ''});
      } else if (type == 'tool_use') {
        parts.add({
          'functionCall': {
            'name': b['name'] ?? '',
            'args': b['input'] ?? <String, dynamic>{},
          },
        });
      } else if (type == 'tool_result') {
        parts.add({
          'functionResponse': {
            'name': b['tool_use_id'] ?? '',
            'response': b['content'] ?? '',
          },
        });
      }
    }
  }
  return {'role': outRole, 'parts': parts};
}

/// Google `Content` → Anthropic message.
Map<String, dynamic> googleToAnthropicContent(Map<String, dynamic> inp) {
  final rawRole = inp['role'] as String? ?? '';
  final role = rawRole == 'model' ? 'assistant' : rawRole;
  if (role != 'user' && role != 'assistant') {
    throw ConvertError('google', 'anthropic', 'unknown role $role');
  }
  final blocks = <Map<String, dynamic>>[];
  final parts = inp['parts'];
  if (parts is List) {
    for (final p in parts) {
      if (p is! Map) continue;
      final text = p['text'];
      final fc = p['functionCall'];
      final fr = p['functionResponse'];
      if (text != null) {
        blocks.add({'type': 'text', 'text': text});
      } else if (fc is Map) {
        blocks.add({
          'type': 'tool_use',
          'id': 'call_${fc['name']}',
          'name': fc['name'],
          'input': fc['args'] ?? <String, dynamic>{},
        });
      } else if (fr is Map) {
        blocks.add({
          'type': 'tool_result',
          'tool_use_id': fr['name'],
          'content': fr['response'],
        });
      }
    }
  }
  return {'role': role, 'content': blocks};
}

/// OpenAI chat message → Google `Content` (via Anthropic).
Map<String, dynamic> openAIToGoogleMessage(Map<String, dynamic> inp) =>
    anthropicToGoogleContent(openAIToAnthropicMessage(inp));
