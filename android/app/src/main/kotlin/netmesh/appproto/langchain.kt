// NetMesh v1.27 — the langchain app-protocol profile (Kotlin).
//
// LangChain and LangGraph: messages, tool calls and tool results.
//
// Parity with Go pkg/appproto/langchain, TypeScript ts/src/appproto/langchain.ts,
// Python py/src/netmesh/appproto/langchain.py and Rust rs/src/langchain.rs.
//
// Envelope type mapping:
//
//     langchain.message
//     langchain.tool.result
//     langchain.tool.call

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The langchain profile.
 *
 * LangChain and LangGraph: messages, tool calls and tool results.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object LangChainProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "langchain"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "1"

    /** The `langchain.message` envelope type. */
    const val TYPE_MESSAGE = "langchain.message"

    /** The `langchain.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "langchain.tool.result"

    /** The `langchain.tool.call` envelope type. */
    const val TYPE_TOOL_CALL = "langchain.tool.call"

    /** Wraps a payload in a `langchain.message` envelope. */
    fun envelopeFromMessage(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MESSAGE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `langchain.tool.result` envelope. */
    fun envelopeFromToolMessage(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `langchain.tool.call` envelope. */
    fun envelopeFromToolCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `langchain.message` envelope. */
    fun parseMessage(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MESSAGE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `langchain.tool.result` envelope. */
    fun parseToolMessage(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `langchain.tool.call` envelope. */
    fun parseToolCall(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_CALL, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
