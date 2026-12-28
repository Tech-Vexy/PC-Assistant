// NetMesh v1.27 — the a2a app-protocol profile (Kotlin).
//
// Google A2A: tasks, messages, artifacts and stream chunks.
//
// Parity with Go pkg/appproto/a2a, TypeScript ts/src/appproto/a2a.ts,
// Python py/src/netmesh/appproto/a2a.py and Rust rs/src/a2a.rs.
//
// Envelope type mapping:
//
//     a2a.task
//     a2a.message
//     a2a.artifact
//     a2a.stream-chunk

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The a2a profile.
 *
 * Google A2A: tasks, messages, artifacts and stream chunks.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object A2AProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "a2a"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "1.0"

    /** The `a2a.task` envelope type. */
    const val TYPE_TASK = "a2a.task"

    /** The `a2a.message` envelope type. */
    const val TYPE_MESSAGE = "a2a.message"

    /** The `a2a.artifact` envelope type. */
    const val TYPE_ARTIFACT = "a2a.artifact"

    /** The `a2a.stream-chunk` envelope type. */
    const val TYPE_STREAM_CHUNK = "a2a.stream-chunk"

    /** Wraps a payload in an `a2a.task` envelope. */
    fun envelopeFromTask(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TASK, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `a2a.message` envelope. */
    fun envelopeFromMessage(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_MESSAGE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `a2a.artifact` envelope. */
    fun envelopeFromArtifact(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_ARTIFACT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in an `a2a.stream-chunk` envelope. */
    fun envelopeFromStreamChunk(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_STREAM_CHUNK, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `a2a.task` envelope. */
    fun parseTask(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TASK, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
