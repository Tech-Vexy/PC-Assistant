// NetMesh v1.27 — the mcp app-protocol profile (Kotlin).
//
// Anthropic MCP: JSON-RPC requests, responses and notifications.
//
// Parity with Go pkg/appproto/mcp, TypeScript ts/src/appproto/mcp.ts,
// Python py/src/netmesh/appproto/mcp.py and Rust rs/src/mcp.rs.
//
// Envelope type mapping:
//
//     mcp.request
//     mcp.response
//     mcp.notification

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json
import netmesh.obj
import netmesh.str

/**
 * The mcp profile.
 *
 * Anthropic MCP: JSON-RPC requests, responses and notifications.
 *
 * The payload travels as a JSON value, the way the other SDKs
 * carry it, so a peer can read the payload without this SDK
 * having to know the framework.
 */
object McpProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "mcp"

    /** The framework version this profile targets. */
    const val CURRENT_VERSION = "2025-06-18"

    /** The `mcp.request` envelope type. */
    const val TYPE_REQUEST = "mcp.request"

    /** The `mcp.response` envelope type. */
    const val TYPE_RESPONSE = "mcp.response"

    /** The `mcp.notification` envelope type. */
    const val TYPE_NOTIFICATION = "mcp.notification"

    /** Wraps a request in a `mcp.request` envelope. */
    fun envelopeFromRequest(self: String, to: String, message: Json): Envelope {
        if (message.str("id").isNullOrEmpty()) {
            throw ProfileException("mcp: request must have an id")
        }
        if (message.str("method").isNullOrEmpty()) {
            throw ProfileException("mcp: request must have a method")
        }
        return wrapProfile(self, to, TYPE_REQUEST, PROTOCOL_NAME, CURRENT_VERSION, message)
    }

    /** Wraps a response in a `mcp.response` envelope. */
    fun envelopeFromResponse(self: String, to: String, message: Json): Envelope {
        if (message.str("id").isNullOrEmpty()) {
            throw ProfileException("mcp: response must have an id")
        }
        return wrapProfile(self, to, TYPE_RESPONSE, PROTOCOL_NAME, CURRENT_VERSION, message)
    }

    /** Wraps a notification in a `mcp.notification` envelope. */
    fun envelopeFromNotification(self: String, to: String, message: Json): Envelope {
        if (message.obj("id") != null) {
            throw ProfileException("mcp: notification must NOT have an id")
        }
        if (message.str("method").isNullOrEmpty()) {
            throw ProfileException("mcp: notification must have a method")
        }
        return wrapProfile(self, to, TYPE_NOTIFICATION, PROTOCOL_NAME, CURRENT_VERSION, message)
    }


    /** The JSON-RPC error codes MCP uses. */
    const val CODE_PARSE_ERROR = -32700L
    const val CODE_INVALID_REQUEST = -32600L
    const val CODE_METHOD_NOT_FOUND = -32601L
    const val CODE_INVALID_PARAMS = -32602L
    const val CODE_INTERNAL_ERROR = -32603L

    /** A JSON-RPC error object. */
    fun newError(code: Long, message: String): Json =
        Json.obj("code" to Json.num(code), "message" to Json.str(message))

    /**
     * The payload of any MCP envelope.
     *
     * MCP has one parse for all three envelope types: the type says
     * what the message is, the payload is the JSON-RPC message.
     */
    fun parse(env: Envelope): Json {
        val problem = checkProfile(env, null, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

}
