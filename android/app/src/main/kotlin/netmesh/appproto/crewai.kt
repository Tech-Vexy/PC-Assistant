// NetMesh v1.27 — the crewai app-protocol profile (Kotlin).
//
// CrewAI: task assignment, task output and crew messages.
//
// Parity with Go pkg/appproto/crewai, TypeScript ts/src/appproto/crewai.ts,
// Python py/src/netmesh/appproto/crewai.py and Rust rs/src/crewai.rs.
//
// Envelope type mapping:
//
//     crewai.task.assign
//     crewai.task.output
//     crewai.task.error
//     crewai.crew.message
//     crewai.crew.complete

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json

/**
 * The crewai profile.
 *
 * CrewAI: task assignment, task output and crew messages.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object CrewAIProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "crewai"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "1"

    /** The `crewai.task.assign` envelope type. */
    const val TYPE_TASK_ASSIGN = "crewai.task.assign"

    /** The `crewai.task.output` envelope type. */
    const val TYPE_TASK_OUTPUT = "crewai.task.output"

    /** The `crewai.task.error` envelope type. */
    const val TYPE_TASK_ERROR = "crewai.task.error"

    /** The `crewai.crew.message` envelope type. */
    const val TYPE_CREW_MESSAGE = "crewai.crew.message"

    /** The `crewai.crew.complete` envelope type. */
    const val TYPE_CREW_COMPLETE = "crewai.crew.complete"

    /** Wraps a payload in a `crewai.task.assign` envelope. */
    fun envelopeFromTaskAssign(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TASK_ASSIGN, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `crewai.task.output` envelope. */
    fun envelopeFromTaskOutput(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TASK_OUTPUT, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `crewai.task.error` envelope. */
    fun envelopeFromTaskError(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_TASK_ERROR, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `crewai.crew.message` envelope. */
    fun envelopeFromCrewMessage(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CREW_MESSAGE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** Wraps a payload in a `crewai.crew.complete` envelope. */
    fun envelopeFromCrewComplete(self: String, to: String, payload: Json): Envelope =
        wrapProfile(self, to, TYPE_CREW_COMPLETE, PROTOCOL_NAME, CURRENT_VERSION, payload)

    /** The payload of a `crewai.task.assign` envelope. */
    fun parseTaskAssign(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TASK_ASSIGN, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `crewai.task.output` envelope. */
    fun parseTaskOutput(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TASK_OUTPUT, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** The payload of a `crewai.task.error` envelope. */
    fun parseTaskError(env: Envelope): Json {
        val problem = checkProfile(env, TYPE_TASK_ERROR, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
