// NetMesh v1.27 — the autogen app-protocol profile (Kotlin).
//
// Microsoft AutoGen: text, tool calls, handoffs and stops.
//
// Parity with Go pkg/appproto/autogen, TypeScript ts/src/appproto/autogen.ts,
// Python py/src/netmesh/appproto/autogen.py and Rust rs/src/autogen.rs.
//
// Envelope type mapping:
//
//     autogen.text
//     autogen.tool.call
//     autogen.tool.result
//     autogen.handoff
//     autogen.stop

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The autogen profile.
 *
 * Microsoft AutoGen: text, tool calls, handoffs and stops.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object AutogenProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "autogen"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "0.4"

    /** The `autogen.text` envelope type. */
    const val TYPE_TEXT = "autogen.text"

    /** The `autogen.tool.call` envelope type. */
    const val TYPE_TOOL_CALL = "autogen.tool.call"

    /** The `autogen.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "autogen.tool.result"

    /** The `autogen.handoff` envelope type. */
    const val TYPE_HANDOFF = "autogen.handoff"

    /** The `autogen.stop` envelope type. */
    const val TYPE_STOP = "autogen.stop"

    /** Wraps a payload in an `autogen.text` envelope. */
    fun envelopeFromText(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TEXT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `autogen.tool.call` envelope. */
    fun envelopeFromToolCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `autogen.tool.result` envelope. */
    fun envelopeFromToolCallResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `autogen.handoff` envelope. */
    fun envelopeFromHandoff(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_HANDOFF, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `autogen.stop` envelope. */
    fun envelopeFromStop(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_STOP, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `autogen.text` envelope. */
    fun parseText(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TEXT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `autogen.tool.call` envelope. */
    fun parseToolCall(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_CALL, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `autogen.tool.result` envelope. */
    fun parseToolCallResult(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
