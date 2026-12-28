package netmesh.appproto

import netmesh.Envelope
import netmesh.Json
import netmesh.PROTOCOL_VERSION
import netmesh.newId
import java.time.Instant

/**
 * The shared plumbing of the app-protocol profiles.
 *
 * A profile says which envelope type carries which payload, and what
 * `appProtocol` and `appVersion` the envelope carries. Everything
 * else — the frame, the signature, the encryption — is the
 * protocol's job, not the profile's.
 */

/**
 * Wraps a payload in an envelope for one profile.
 *
 * The profile names the envelope type; the protocol names the
 * version.
 */
fun wrapProfile(
    self: String,
    to: String,
    kind: String,
    protocol: String,
    version: String,
    payload: Json
): Envelope = Envelope(
    type = kind,
    version = PROTOCOL_VERSION,
    from = self,
    to = to,
    sessionId = "",
    id = newId(),
    ts = Instant.now(),
    ttl = 0,
    appProtocol = protocol,
    appVersion = version,
    payload = payload,
    signature = ""
)

/**
 * Checks that an envelope really belongs to the profile and carries
 * the expected type.
 *
 * It returns the problem, or null when the envelope is right. A null
 * expected type checks only the profile.
 */
fun checkProfile(env: Envelope, expectedType: String?, protocol: String): String? {
    if (env.appProtocol != protocol) {
        return "$protocol: wrong app protocol \"${env.appProtocol}\""
    }
    if (expectedType != null && env.type != expectedType) {
        return "$protocol: wrong type \"${env.type}\", want \"$expectedType\""
    }
    return null
}

/** Raised when an envelope does not belong to the profile it was read as. */
class ProfileException(message: String) : Exception(message)
