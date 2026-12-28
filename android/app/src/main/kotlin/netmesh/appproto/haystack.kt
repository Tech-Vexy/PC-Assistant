// NetMesh v1.27 — the haystack app-protocol profile (Kotlin).
//
// Haystack: pipeline runs, agent messages, components and tools.
//
// Parity with Go pkg/appproto/haystack, TypeScript ts/src/appproto/haystack.ts,
// Python py/src/netmesh/appproto/haystack.py and Rust rs/src/haystack.rs.
//
// Envelope type mapping:
//
//     haystack.pipeline.run
//     haystack.pipeline.result
//     haystack.agent.message
//     haystack.tool.call
//     haystack.tool.result
//     haystack.component.input
//     haystack.component.output

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The haystack profile.
 *
 * Haystack: pipeline runs, agent messages, components and tools.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object HaystackProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "haystack"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "2"

    /** The `haystack.pipeline.run` envelope type. */
    const val TYPE_PIPELINE_RUN = "haystack.pipeline.run"

    /** The `haystack.pipeline.result` envelope type. */
    const val TYPE_PIPELINE_RESULT = "haystack.pipeline.result"

    /** The `haystack.agent.message` envelope type. */
    const val TYPE_AGENT_MESSAGE = "haystack.agent.message"

    /** The `haystack.tool.call` envelope type. */
    const val TYPE_TOOL_CALL = "haystack.tool.call"

    /** The `haystack.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "haystack.tool.result"

    /** The `haystack.component.input` envelope type. */
    const val TYPE_COMPONENT_INPUT = "haystack.component.input"

    /** The `haystack.component.output` envelope type. */
    const val TYPE_COMPONENT_OUTPUT = "haystack.component.output"

    /** Wraps a payload in a `haystack.pipeline.run` envelope. */
    fun envelopeFromPipelineRunRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_PIPELINE_RUN, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `haystack.pipeline.result` envelope. */
    fun envelopeFromPipelineRunResponse(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_PIPELINE_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `haystack.agent.message` envelope. */
    fun envelopeFromChatMessage(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_AGENT_MESSAGE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `haystack.tool.call` envelope. */
    fun envelopeFromToolCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `haystack.tool.result` envelope. */
    fun envelopeFromToolResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `haystack.component.input` envelope. */
    fun envelopeFromComponentInput(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_COMPONENT_INPUT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `haystack.component.output` envelope. */
    fun envelopeFromComponentOutput(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_COMPONENT_OUTPUT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `haystack.pipeline.run` envelope. */
    fun parsePipelineRunRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_PIPELINE_RUN, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `haystack.pipeline.result` envelope. */
    fun parsePipelineRunResponse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_PIPELINE_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `haystack.agent.message` envelope. */
    fun parseChatMessage(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_AGENT_MESSAGE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `haystack.tool.call` envelope. */
    fun parseToolCall(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_CALL, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `haystack.tool.result` envelope. */
    fun parseToolResult(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
