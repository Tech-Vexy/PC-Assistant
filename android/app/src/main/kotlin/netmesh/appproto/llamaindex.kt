// NetMesh v1.27 — the llamaindex app-protocol profile (Kotlin).
//
// LlamaIndex: chat and query exchanges, agent steps and tools.
//
// Parity with Go pkg/appproto/llamaindex, TypeScript ts/src/appproto/llamaindex.ts,
// Python py/src/netmesh/appproto/llamaindex.py and Rust rs/src/llamaindex.rs.
//
// Envelope type mapping:
//
//     llamaindex.chat.request
//     llamaindex.chat.response
//     llamaindex.query.request
//     llamaindex.query.response
//     llamaindex.agent.step
//     llamaindex.tool.call
//     llamaindex.tool.result

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The llamaindex profile.
 *
 * LlamaIndex: chat and query exchanges, agent steps and tools.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object LlamaIndexProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "llamaindex"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "0.10"

    /** The `llamaindex.chat.request` envelope type. */
    const val TYPE_CHAT_REQUEST = "llamaindex.chat.request"

    /** The `llamaindex.chat.response` envelope type. */
    const val TYPE_CHAT_RESPONSE = "llamaindex.chat.response"

    /** The `llamaindex.query.request` envelope type. */
    const val TYPE_QUERY_REQUEST = "llamaindex.query.request"

    /** The `llamaindex.query.response` envelope type. */
    const val TYPE_QUERY_RESPONSE = "llamaindex.query.response"

    /** The `llamaindex.agent.step` envelope type. */
    const val TYPE_AGENT_STEP = "llamaindex.agent.step"

    /** The `llamaindex.tool.call` envelope type. */
    const val TYPE_TOOL_CALL = "llamaindex.tool.call"

    /** The `llamaindex.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "llamaindex.tool.result"

    /** Wraps a payload in a `llamaindex.chat.request` envelope. */
    fun envelopeFromChatRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CHAT_REQUEST, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `llamaindex.chat.response` envelope. */
    fun envelopeFromChatResponse(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CHAT_RESPONSE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `llamaindex.query.request` envelope. */
    fun envelopeFromQueryRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_QUERY_REQUEST, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `llamaindex.query.response` envelope. */
    fun envelopeFromQueryResponse(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_QUERY_RESPONSE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `llamaindex.agent.step` envelope. */
    fun envelopeFromAgentStep(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_AGENT_STEP, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `llamaindex.tool.call` envelope. */
    fun envelopeFromToolCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `llamaindex.tool.result` envelope. */
    fun envelopeFromToolResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `llamaindex.chat.request` envelope. */
    fun parseChatRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_CHAT_REQUEST, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `llamaindex.chat.response` envelope. */
    fun parseChatResponse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_CHAT_RESPONSE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `llamaindex.query.request` envelope. */
    fun parseQueryRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_QUERY_REQUEST, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `llamaindex.query.response` envelope. */
    fun parseQueryResponse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_QUERY_RESPONSE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `llamaindex.agent.step` envelope. */
    fun parseAgentStep(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_AGENT_STEP, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
