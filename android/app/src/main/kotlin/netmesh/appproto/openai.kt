// NetMesh v1.27 — the openai app-protocol profile (Kotlin).
//
// OpenAI Chat Completions: requests, responses, chunks and tool results.
//
// Parity with Go pkg/appproto/openai, TypeScript ts/src/appproto/openai.ts,
// Python py/src/netmesh/appproto/openai.py and Rust rs/src/openai.rs.
//
// Envelope type mapping:
//
//     openai.chat.request
//     openai.chat.response
//     openai.chat.chunk
//     openai.tool.result

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The openai profile.
 *
 * OpenAI Chat Completions: requests, responses, chunks and tool results.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object OpenAIProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "openai"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "2025-01-01"

    /** The `openai.chat.request` envelope type. */
    const val TYPE_CHAT_REQUEST = "openai.chat.request"

    /** The `openai.chat.response` envelope type. */
    const val TYPE_CHAT_RESPONSE = "openai.chat.response"

    /** The `openai.chat.chunk` envelope type. */
    const val TYPE_CHAT_CHUNK = "openai.chat.chunk"

    /** The `openai.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "openai.tool.result"

    /** Wraps a payload in an `openai.chat.request` envelope. */
    fun envelopeFromRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CHAT_REQUEST, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai.chat.response` envelope. */
    fun envelopeFromResponse(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CHAT_RESPONSE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai.chat.chunk` envelope. */
    fun envelopeFromChunk(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CHAT_CHUNK, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a tool result in a `openai.tool.result` envelope. */
    fun envelopeFromToolResult(self: String, to: String, toolCallId: String, content: String): Envelope {
        val payload = Json.obj(
            "role" to Json.str("tool"),
            "content" to Json.str(content),
            "tool_call_id" to Json.str(toolCallId),
        )
        return wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)
    }

    /** The payload of a `openai.chat.request` envelope. */
    fun parseRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_CHAT_REQUEST, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai.chat.response` envelope. */
    fun parseResponse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_CHAT_RESPONSE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai.chat.chunk` envelope. */
    fun parseChunk(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_CHAT_CHUNK, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai.tool.result` envelope. */
    fun parseToolResult(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
