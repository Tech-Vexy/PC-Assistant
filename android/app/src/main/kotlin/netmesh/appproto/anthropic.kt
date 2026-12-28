// NetMesh v1.27 — the anthropic app-protocol profile (Kotlin).
//
// Anthropic Messages: requests, responses, events and tool blocks.
//
// Parity with Go pkg/appproto/anthropic, TypeScript ts/src/appproto/anthropic.ts,
// Python py/src/netmesh/appproto/anthropic.py and Rust rs/src/anthropic.rs.
//
// Envelope type mapping:
//
//     anthropic.messages.request
//     anthropic.messages.response
//     anthropic.messages.event
//     anthropic.tool.use
//     anthropic.tool.result

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The anthropic profile.
 *
 * Anthropic Messages: requests, responses, events and tool blocks.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object AnthropicProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "anthropic"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "2025-01-01"

    /** The `anthropic.messages.request` envelope type. */
    const val TYPE_MESSAGES_REQUEST = "anthropic.messages.request"

    /** The `anthropic.messages.response` envelope type. */
    const val TYPE_MESSAGES_RESPONSE = "anthropic.messages.response"

    /** The `anthropic.messages.event` envelope type. */
    const val TYPE_MESSAGES_EVENT = "anthropic.messages.event"

    /** The `anthropic.tool.use` envelope type. */
    const val TYPE_TOOL_USE = "anthropic.tool.use"

    /** The `anthropic.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "anthropic.tool.result"

    /** Wraps a payload in an `anthropic.messages.request` envelope. */
    fun envelopeFromRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MESSAGES_REQUEST, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `anthropic.messages.response` envelope. */
    fun envelopeFromResponse(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MESSAGES_RESPONSE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `anthropic.messages.event` envelope. */
    fun envelopeFromEvent(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MESSAGES_EVENT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a tool use in a `anthropic.tool.use` envelope. */
    fun envelopeFromToolUse(self: String, to: String, id: String, name: String, input: Json): Envelope {
        val payload = Json.obj(
            "type" to Json.str("tool_use"),
            "id" to Json.str(id),
            "name" to Json.str(name),
            "input" to input,
        )
        return wrapProfile(self, to, TYPE_TOOL_USE, PROTOCOL_NAME, CURRENT_VERSION, payload)
    }

    /** Wraps a tool result in a `anthropic.tool.result` envelope. */
    fun envelopeFromToolResult(self: String, to: String, toolUseId: String, content: Json, isError: Boolean): Envelope {
        val fields = linkedMapOf<String, Json>(
            "type" to Json.str("tool_result"),
            "tool_use_id" to Json.str(toolUseId),
            "content" to content,
        )
        if (isError) fields["is_error"] = Json.bool(true)
        return wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, Json.Obj(fields))
    }

    /** The payload of a `anthropic.messages.request` envelope. */
    fun parseRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MESSAGES_REQUEST, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `anthropic.messages.response` envelope. */
    fun parseResponse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MESSAGES_RESPONSE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `anthropic.messages.event` envelope. */
    fun parseEvent(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MESSAGES_EVENT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `anthropic.tool.use` envelope. */
    fun parseToolUse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_USE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `anthropic.tool.result` envelope. */
    fun parseToolResult(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
