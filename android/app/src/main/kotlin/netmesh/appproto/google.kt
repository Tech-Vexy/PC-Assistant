// NetMesh v1.27 — the google app-protocol profile (Kotlin).
//
// Google Gemini: generate requests and responses, function calls and responses.
//
// Parity with Go pkg/appproto/google, TypeScript ts/src/appproto/google.ts,
// Python py/src/netmesh/appproto/google.py and Rust rs/src/google.rs.
//
// Envelope type mapping:
//
//     google.generate.request
//     google.generate.response
//     google.function.call
//     google.function.response

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The google profile.
 *
 * Google Gemini: generate requests and responses, function calls and responses.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object GoogleProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "google"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "v1beta"

    /** The `google.generate.request` envelope type. */
    const val TYPE_GENERATE_REQUEST = "google.generate.request"

    /** The `google.generate.response` envelope type. */
    const val TYPE_GENERATE_RESPONSE = "google.generate.response"

    /** The `google.function.call` envelope type. */
    const val TYPE_FUNCTION_CALL = "google.function.call"

    /** The `google.function.response` envelope type. */
    const val TYPE_FUNCTION_RESPONSE = "google.function.response"

    /** Wraps a payload in a `google.generate.request` envelope. */
    fun envelopeFromRequest(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_GENERATE_REQUEST, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `google.generate.response` envelope. */
    fun envelopeFromResponse(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_GENERATE_RESPONSE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `google.function.call` envelope. */
    fun envelopeFromFunctionCall(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_FUNCTION_CALL, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `google.function.response` envelope. */
    fun envelopeFromFunctionResponse(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_FUNCTION_RESPONSE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `google.generate.request` envelope. */
    fun parseRequest(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_GENERATE_REQUEST, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `google.generate.response` envelope. */
    fun parseResponse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_GENERATE_RESPONSE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `google.function.call` envelope. */
    fun parseFunctionCall(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_FUNCTION_CALL, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `google.function.response` envelope. */
    fun parseFunctionResponse(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_FUNCTION_RESPONSE, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
