// NetMesh v1.27 — the dspy app-protocol profile (Kotlin).
//
// DSPy: signature prediction, module forward passes and optimization.
//
// Parity with Go pkg/appproto/dspy, TypeScript ts/src/appproto/dspy.ts,
// Python py/src/netmesh/appproto/dspy.py and Rust rs/src/dspy.rs.
//
// Envelope type mapping:
//
//     dspy.signature.predict
//     dspy.signature.predict.result
//     dspy.module.forward
//     dspy.module.forward.result
//     dspy.optimize
//     dspy.optimize.result
//     dspy.tool.call
//     dspy.tool.result

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The dspy profile.
 *
 * DSPy: signature prediction, module forward passes and optimization.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object DspyProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "dspy"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "2.6"

    /** The `dspy.signature.predict` envelope type. */
    const val TYPE_SIGNATURE_PREDICT = "dspy.signature.predict"

    /** The `dspy.signature.predict.result` envelope type. */
    const val TYPE_SIGNATURE_PREDICT_RESULT = "dspy.signature.predict.result"

    /** The `dspy.module.forward` envelope type. */
    const val TYPE_MODULE_FORWARD = "dspy.module.forward"

    /** The `dspy.module.forward.result` envelope type. */
    const val TYPE_MODULE_FORWARD_RESULT = "dspy.module.forward.result"

    /** The `dspy.optimize` envelope type. */
    const val TYPE_OPTIMIZE = "dspy.optimize"

    /** The `dspy.optimize.result` envelope type. */
    const val TYPE_OPTIMIZE_RESULT = "dspy.optimize.result"

    /** The `dspy.tool.call` envelope type. */
    const val TYPE_TOOL_CALL = "dspy.tool.call"

    /** The `dspy.tool.result` envelope type. */
    const val TYPE_TOOL_RESULT = "dspy.tool.result"

    /** Wraps a payload in a `dspy.signature.predict` envelope. */
    fun envelopeFromPredictRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_SIGNATURE_PREDICT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `dspy.signature.predict.result` envelope. */
    fun envelopeFromPredictResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_SIGNATURE_PREDICT_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `dspy.module.forward` envelope. */
    fun envelopeFromModuleForwardRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MODULE_FORWARD, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `dspy.module.forward.result` envelope. */
    fun envelopeFromModuleForwardResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MODULE_FORWARD_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `dspy.optimize` envelope. */
    fun envelopeFromOptimizationStepRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_OPTIMIZE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `dspy.optimize.result` envelope. */
    fun envelopeFromOptimizationStepResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_OPTIMIZE_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `dspy.tool.call` envelope. */
    fun envelopeFromToolCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `dspy.tool.result` envelope. */
    fun envelopeFromToolResult(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TOOL_RESULT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `dspy.signature.predict` envelope. */
    fun parsePredictRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_SIGNATURE_PREDICT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `dspy.signature.predict.result` envelope. */
    fun parsePredictResult(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_SIGNATURE_PREDICT_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `dspy.module.forward` envelope. */
    fun parseModuleForwardRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MODULE_FORWARD, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `dspy.module.forward.result` envelope. */
    fun parseModuleForwardResult(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_MODULE_FORWARD_RESULT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
