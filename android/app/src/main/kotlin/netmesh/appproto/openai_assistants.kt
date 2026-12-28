// NetMesh v1.27 — the openai-assistants app-protocol profile (Kotlin).
//
// OpenAI Assistants: threads, messages, runs and tool outputs.
//
// Parity with Go pkg/appproto/openai_assistants, TypeScript ts/src/appproto/openai-assistants.ts,
// Python py/src/netmesh/appproto/openai_assistants.py and Rust rs/src/openai_assistants.rs.
//
// Envelope type mapping:
//
//     openai_assistants.thread.create
//     openai_assistants.thread.get
//     openai_assistants.message.create
//     openai_assistants.message
//     openai_assistants.run.create
//     openai_assistants.run.get
//     openai_assistants.tool.result
//     openai_assistants.tool.call

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The openai-assistants profile.
 *
 * OpenAI Assistants: threads, messages, runs and tool outputs.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object OpenAIAssistantsProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "openai-assistants"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "2025-01-01"

    /** The `openai_assistants.thread.create` envelope type. */
    const val TYPE_THREAD_CREATE = "openai_assistants.thread.create"

    /** The `openai_assistants.thread.get` envelope type. */
    const val TYPE_THREAD_GET = "openai_assistants.thread.get"

    /** The `openai_assistants.message.create` envelope type. */
    const val TYPE_MESSAGE_CREATE = "openai_assistants.message.create"

    /** The `openai_assistants.message` envelope type. */
    const val TYPE_MESSAGE = "openai_assistants.message"

    /** The `openai_assistants.run.create` envelope type. */
    const val TYPE_RUN_CREATE = "openai_assistants.run.create"

    /** The `openai_assistants.run.get` envelope type. */
    const val TYPE_RUN_GET = "openai_assistants.run.get"

    /** The `openai_assistants.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "openai_assistants.tool.result"

    /** The `openai_assistants.tool.call` envelope type. */
    const val TYPE_TOOL_CALL = "openai_assistants.tool.call"

    /** Wraps a payload in an `openai_assistants.thread.create` envelope. */
    fun envelopeFromCreateThread(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_THREAD_CREATE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai_assistants.thread.get` envelope. */
    fun envelopeFromThread(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_THREAD_GET, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai_assistants.message.create` envelope. */
    fun envelopeFromCreateMessage(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MESSAGE_CREATE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai_assistants.message` envelope. */
    fun envelopeFromMessage(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MESSAGE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai_assistants.run.create` envelope. */
    fun envelopeFromCreateRun(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_RUN_CREATE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai_assistants.run.get` envelope. */
    fun envelopeFromRun(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_RUN_GET, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai_assistants.tool.result` envelope. */
    fun envelopeFromToolOutputs(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `openai_assistants.tool.call` envelope. */
    fun envelopeFromToolCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `openai_assistants.thread.create` envelope. */
    fun parseCreateThread(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_THREAD_CREATE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai_assistants.thread.get` envelope. */
    fun parseThread(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_THREAD_GET, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai_assistants.message.create` envelope. */
    fun parseCreateMessage(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MESSAGE_CREATE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai_assistants.message` envelope. */
    fun parseMessage(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MESSAGE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai_assistants.run.create` envelope. */
    fun parseCreateRun(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_RUN_CREATE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai_assistants.run.get` envelope. */
    fun parseRun(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_RUN_GET, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `openai_assistants.tool.result` envelope. */
    fun parseToolOutputs(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TOOL_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
