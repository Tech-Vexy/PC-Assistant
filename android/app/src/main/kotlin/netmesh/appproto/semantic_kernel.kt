// NetMesh v1.27 — the semantic-kernel app-protocol profile (Kotlin).
//
// Microsoft Semantic Kernel: chat, function calls, results and plans.
//
// Parity with Go pkg/appproto/semantic_kernel, TypeScript ts/src/appproto/semantic_kernel.ts,
// Python py/src/netmesh/appproto/semantic_kernel.py and Rust rs/src/semantic_kernel.rs.
//
// Envelope type mapping:
//
//     semantic-kernel.chat
//     semantic-kernel.function.call
//     semantic-kernel.function.result
//     semantic-kernel.plan

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The semantic-kernel profile.
 *
 * Microsoft Semantic Kernel: chat, function calls, results and plans.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object SemanticKernelProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "semantic-kernel"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "1"

    /** The `semantic-kernel.chat` envelope type. */
    const val TYPE_CHAT = "semantic-kernel.chat"

    /** The `semantic-kernel.function.call` envelope type. */
    const val TYPE_FUNCTION_CALL = "semantic-kernel.function.call"

    /** The `semantic-kernel.function.result` envelope type. */
    const val TYPE_FUNCTION_RESULT = "semantic-kernel.function.result"

    /** The `semantic-kernel.plan` envelope type. */
    const val TYPE_PLAN = "semantic-kernel.plan"

    /** Wraps a payload in a `semantic-kernel.chat` envelope. */
    fun envelopeFromChat(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CHAT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `semantic-kernel.function.call` envelope. */
    fun envelopeFromFunctionCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_FUNCTION_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `semantic-kernel.function.result` envelope. */
    fun envelopeFromFunctionResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_FUNCTION_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `semantic-kernel.plan` envelope. */
    fun envelopeFromPlan(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_PLAN, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `semantic-kernel.chat` envelope. */
    fun parseChat(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_CHAT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `semantic-kernel.function.call` envelope. */
    fun parseFunctionCall(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_FUNCTION_CALL, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `semantic-kernel.function.result` envelope. */
    fun parseFunctionResult(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_FUNCTION_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `semantic-kernel.plan` envelope. */
    fun parsePlan(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_PLAN, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
