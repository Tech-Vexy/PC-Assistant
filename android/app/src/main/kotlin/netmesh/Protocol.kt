package netmesh

import java.io.InputStream
import java.io.OutputStream
import java.security.SecureRandom
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

/** The wire protocol version. */
const val PROTOCOL_VERSION = "1"

/** The largest frame the protocol allows, in bytes. */
const val MAX_FRAME_BYTES = 16 * 1024 * 1024

/** The message types — SPEC §9.3. */
object MessageType {
    const val HELLO = "HELLO"
    const val WELCOME = "WELCOME"
    const val CHALLENGE = "CHALLENGE"
    const val RESPONSE = "RESPONSE"
    const val READY = "READY"
    const val READY_ACK = "READY_ACK"
    const val SKILL_REQUEST = "SKILL_REQUEST"
    const val SKILL_RESPONSE = "SKILL_RESPONSE"
    const val PING = "PING"
    const val PONG = "PONG"
    const val ERROR = "ERROR"
    const val BYE = "BYE"
}

/**
 * The wire envelope — every message on the wire is one of these.
 *
 * The header (type, from, to, session, id) stays in the clear so a
 * relay can route it; the payload is encrypted by the session.
 */
data class Envelope(
    val type: String,
    val version: String,
    val from: String,
    val to: String,
    val sessionId: String,
    val id: String,
    val ts: Instant,
    val ttl: Int,
    val appProtocol: String,
    val appVersion: String,
    val payload: Json,
    val signature: String
) {

    /** The envelope as a JSON object — the wire form. */
    fun toMap(): Json.Obj {
        val fields = LinkedHashMap<String, Json>()
        fields["type"] = Json.str(type)
        fields["version"] = Json.str(version)
        fields["from"] = Json.str(from)
        fields["to"] = Json.str(to)
        fields["sessionId"] = Json.str(sessionId)
        fields["id"] = Json.str(id)
        fields["ts"] = Json.str(formatWireTime(ts))
        if (ttl > 0) fields["ttl"] = Json.num(ttl)
        if (appProtocol.isNotEmpty()) fields["appProtocol"] = Json.str(appProtocol)
        if (appVersion.isNotEmpty()) fields["appVersion"] = Json.str(appVersion)
        fields["payload"] = payload
        fields["signature"] = Json.str(signature)
        return Json.Obj(fields)
    }

    /** The wire bytes of the envelope. */
    fun toBytes(): ByteArray = JsonWriter.bytes(toMap())

    companion object {
        /** Formats a timestamp for the wire. */
        fun formatWireTime(instant: Instant): String =
            DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC).format(instant)

        /** Parses a wire timestamp. */
        fun parseWireTime(text: String): Instant? = runCatching {
            java.time.OffsetDateTime.parse(text).toInstant()
        }.getOrNull() ?: runCatching {
            java.time.LocalDateTime.parse(text.removeSuffix("Z"), DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS"))
                .toInstant(ZoneOffset.UTC)
        }.getOrNull()

        /** Builds an envelope from its wire form. */
        fun fromMap(map: Json.Obj): Envelope {
            val payload = map.objectValue?.fields?.get("payload") ?: Json.Null
            return Envelope(
                type = map.str("type") ?: "",
                version = map.str("version") ?: "",
                from = map.str("from") ?: "",
                to = map.str("to") ?: "",
                sessionId = map.str("sessionId") ?: "",
                id = map.str("id") ?: "",
                ts = parseWireTime(map.str("ts") ?: "") ?: Instant.EPOCH,
                ttl = (map.obj("ttl") as? Json.Num)?.text?.toIntOrNull() ?: 0,
                appProtocol = map.str("appProtocol") ?: "",
                appVersion = map.str("appVersion") ?: "",
                payload = payload,
                signature = map.str("signature") ?: ""
            )
        }

        /** Builds an envelope from its wire bytes. */
        fun fromBytes(bytes: ByteArray): Envelope {
            val parsed = JsonParser.parse(bytes)
            val map = parsed.objectValue ?: throw IllegalArgumentException("the envelope is not a JSON object")
            return fromMap(map)
        }
    }
}

/**
 * The canonical bytes of an envelope — the bytes the signature
 * covers.
 *
 * Every field is always present, the timestamp is truncated to
 * milliseconds, and the payload is canonicalised too. The signature
 * field itself is empty: the signature covers everything else.
 */
fun envelopeCanonicalBytes(env: Envelope): ByteArray {
    val fields = LinkedHashMap<String, Json>()
    fields["type"] = Json.str(env.type)
    fields["version"] = Json.str(env.version)
    fields["from"] = Json.str(env.from)
    fields["to"] = Json.str(env.to)
    fields["sessionId"] = Json.str(env.sessionId)
    fields["id"] = Json.str(env.id)
    fields["ts"] = Json.str(AgentCard.formatCardTime(env.ts))
    fields["payload"] = env.payload
    fields["signature"] = Json.str("")
    if (env.ttl > 0) fields["ttl"] = Json.num(env.ttl)
    if (env.appProtocol.isNotEmpty()) fields["appProtocol"] = Json.str(env.appProtocol)
    if (env.appVersion.isNotEmpty()) fields["appVersion"] = Json.str(env.appVersion)
    return Canonical.bytes(Json.Obj(fields))
}

/** Verifies an envelope's signature against the canonical bytes. */
fun verifyEnvelope(env: Envelope, publicKey: ByteArray): Boolean {
    val signature = env.signature.unhex() ?: return false
    return verifyEd25519(publicKey, envelopeCanonicalBytes(env), signature)
}

/**
 * Writes envelopes to a stream.
 *
 * The frame is a 4-byte big-endian length and the JSON.
 */
class FrameWriter(private val out: OutputStream) {

    /** Writes one envelope, signed with the key. */
    fun write(env: Envelope, signer: KeyPair?): Envelope {
        val signed = if (signer == null) env else env.copy(signature = signer.sign(envelopeCanonicalBytes(env)).hex())
        val raw = signed.toBytes()
        require(raw.size <= MAX_FRAME_BYTES) { "protocol: frame too large: ${raw.size} bytes" }
        val header = byteArrayOf(
            ((raw.size shr 24) and 0xff).toByte(),
            ((raw.size shr 16) and 0xff).toByte(),
            ((raw.size shr 8) and 0xff).toByte(),
            (raw.size and 0xff).toByte()
        )
        out.write(header)
        out.write(raw)
        out.flush()
        return signed
    }
}

/** Reads envelopes from a stream. */
class FrameReader(private val input: InputStream) {

    /** Reads one envelope. */
    fun read(): Envelope {
        val header = ByteArray(4)
        readFully(header)
        val size = ((header[0].toInt() and 0xff) shl 24) or
            ((header[1].toInt() and 0xff) shl 16) or
            ((header[2].toInt() and 0xff) shl 8) or
            (header[3].toInt() and 0xff)
        if (size == 0 || size > MAX_FRAME_BYTES) {
            throw ProtocolException("protocol: bad frame length $size")
        }
        val raw = ByteArray(size)
        readFully(raw)
        val env = Envelope.fromBytes(raw)
        if (!isSupportedVersion(env.version)) {
            throw ProtocolException("protocol: unsupported version \"${env.version}\"")
        }
        return env
    }

    private fun readFully(buffer: ByteArray) {
        var read = 0
        while (read < buffer.size) {
            val n = input.read(buffer, read, buffer.size - read)
            if (n < 0) throw ProtocolException("protocol: the stream ended mid-frame")
            read += n
        }
    }
}

/** Whether this SDK accepts a wire version. */
fun isSupportedVersion(version: String): Boolean =
    version.isEmpty() || version == PROTOCOL_VERSION || version == "1.0" || version == "1.1"

/** Raised when the wire breaks the protocol. */
class ProtocolException(message: String) : Exception(message)

/** Compares two byte arrays lexicographically. */
fun compareBytes(a: ByteArray, b: ByteArray): Int {
    val n = minOf(a.size, b.size)
    for (i in 0 until n) {
        val diff = (a[i].toInt() and 0xff) - (b[i].toInt() and 0xff)
        if (diff != 0) return diff
    }
    return a.size - b.size
}

/** A fresh 16-byte hex id. */
fun newId(): String {
    val bytes = ByteArray(16)
    SecureRandom().nextBytes(bytes)
    return bytes.hex()
}

/** A fresh 16-byte hex nonce. */
fun newNonce(): String {
    val bytes = ByteArray(16)
    SecureRandom().nextBytes(bytes)
    return bytes.hex()
}

/** A fresh session identifier. */
fun newSessionId(): String {
    val bytes = ByteArray(16)
    SecureRandom().nextBytes(bytes)
    val hex = bytes.hex()
    return "${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-" +
        "${hex.substring(16, 20)}-${hex.substring(20, 32)}"
}

/**
 * The X25519 session key derivation.
 *
 * The salt commits to the *unordered* pair of identities, so both
 * sides derive the same key, and a substituted ephemeral produces a
 * different one.
 */
object SessionKeys {

    /** The HKDF label. It is part of the wire contract. */
    const val INFO = "netmesh-v1.5-session-key-v1"

    /** The 32-byte session key. */
    fun derive(localPublic: ByteArray, remotePublic: ByteArray, shared: ByteArray): ByteArray {
        require(localPublic.size == 32) { "the local public key must be 32 bytes" }
        require(remotePublic.size == 32) { "the remote public key must be 32 bytes" }
        require(shared.size == 32) { "the shared secret must be 32 bytes" }
        var a = localPublic.copyOf()
        var b = remotePublic.copyOf()
        if (compareBytes(a, b) > 0) {
            val swap = a
            a = b
            b = swap
        }
        val salt = sha256(a + b)
        return Hkdf.derive(salt, shared, INFO.toByteArray(Charsets.UTF_8), 32)
    }
}

/** The NetMesh-native feature bits a peer advertises in its HELLO. */
class HelloCapabilities(
    val storeAndForward: Boolean = false,
    val relay: Boolean = false,
    val delegation: Boolean = false,
    val skillExchange: Boolean = false
) {
    fun toMap(): Json.Obj = Json.obj(
        "storeAndForward" to Json.bool(storeAndForward),
        "relay" to Json.bool(relay),
        "delegation" to Json.bool(delegation),
        "skillExchange" to Json.bool(skillExchange)
    )

    companion object {
        /** Reads the capabilities out of a payload. */
        fun fromMap(map: Json.Obj): HelloCapabilities = HelloCapabilities(
            storeAndForward = (map.obj("storeAndForward") as? Json.Bool)?.value ?: false,
            relay = (map.obj("relay") as? Json.Bool)?.value ?: false,
            delegation = (map.obj("delegation") as? Json.Bool)?.value ?: false,
            skillExchange = (map.obj("skillExchange") as? Json.Bool)?.value ?: false
        )
    }
}

/** The HELLO payload. */
class HelloPayload(
    val card: AgentCard?,
    val capabilities: HelloCapabilities,
    val nonce: String,
    val ephemeral: String,
    val protocols: List<String> = emptyList(),
    val transports: List<Json> = emptyList()
) {
    fun toMap(): Json.Obj {
        val fields = LinkedHashMap<String, Json>()
        fields["version"] = Json.str(PROTOCOL_VERSION)
        fields["card"] = card?.toMap() ?: Json.Null
        fields["protocols"] = Json.arrOfStrings(protocols)
        fields["caps"] = capabilities.toMap()
        fields["transports"] = Json.arr(transports)
        fields["nonce"] = Json.str(nonce)
        if (ephemeral.isNotEmpty()) fields["ephemeral"] = Json.str(ephemeral)
        return Json.Obj(fields)
    }

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): HelloPayload {
            val cardMap = map.obj("card")?.objectValue
            return HelloPayload(
                card = cardMap?.let { AgentCard.fromMap(it) },
                capabilities = map.obj("caps")?.objectValue?.let { HelloCapabilities.fromMap(it) } ?: HelloCapabilities(),
                nonce = map.str("nonce") ?: "",
                ephemeral = map.str("ephemeral") ?: "",
                protocols = map.strings("protocols") ?: emptyList(),
                transports = map.obj("transports")?.arrayValue ?: emptyList()
            )
        }
    }
}

/** The WELCOME payload. */
class WelcomePayload(
    val card: AgentCard?,
    val capabilities: HelloCapabilities,
    val status: String,
    val reason: String,
    val peerNonce: String,
    val nonce: String,
    val ephemeral: String
) {
    fun toMap(): Json.Obj {
        val fields = LinkedHashMap<String, Json>()
        fields["card"] = card?.toMap() ?: Json.Null
        fields["version"] = Json.str(PROTOCOL_VERSION)
        fields["protocols"] = Json.arrOfStrings(emptyList())
        fields["caps"] = capabilities.toMap()
        fields["transports"] = Json.arr(emptyList())
        fields["status"] = Json.str(status)
        if (reason.isNotEmpty()) fields["reason"] = Json.str(reason)
        fields["peerNonce"] = Json.str(peerNonce)
        fields["nonce"] = Json.str(nonce)
        if (ephemeral.isNotEmpty()) fields["ephemeral"] = Json.str(ephemeral)
        return Json.Obj(fields)
    }

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): WelcomePayload {
            val cardMap = map.obj("card")?.objectValue
            return WelcomePayload(
                card = cardMap?.let { AgentCard.fromMap(it) },
                capabilities = map.obj("caps")?.objectValue?.let { HelloCapabilities.fromMap(it) } ?: HelloCapabilities(),
                status = map.str("status") ?: "",
                reason = map.str("reason") ?: "",
                peerNonce = map.str("peerNonce") ?: "",
                nonce = map.str("nonce") ?: "",
                ephemeral = map.str("ephemeral") ?: ""
            )
        }
    }
}

/** The CHALLENGE payload. */
class ChallengePayload(val payload: String, val issuedAt: Instant) {
    fun toMap(): Json.Obj = Json.obj(
        "payload" to Json.str(payload),
        "issuedAt" to Json.str(Envelope.formatWireTime(issuedAt))
    )

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): ChallengePayload = ChallengePayload(
            payload = map.str("payload") ?: "",
            issuedAt = Envelope.parseWireTime(map.str("issuedAt") ?: "") ?: Instant.EPOCH
        )
    }
}

/** The RESPONSE payload. */
class ResponsePayload(val digest: String) {
    fun toMap(): Json.Obj = Json.obj("digest" to Json.str(digest))

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): ResponsePayload = ResponsePayload(map.str("digest") ?: "")
    }
}

/** The READY payload. */
class ReadyPayload(val sessionId: String, val topics: List<String>) {
    fun toMap(): Json.Obj = Json.obj(
        "sessionId" to Json.str(sessionId),
        "topics" to Json.arrOfStrings(topics)
    )

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): ReadyPayload = ReadyPayload(
            sessionId = map.str("sessionId") ?: "",
            topics = map.strings("topics") ?: emptyList()
        )
    }
}

/** The READY_ACK payload. */
class ReadyAckPayload(val sessionId: String) {
    fun toMap(): Json.Obj = Json.obj("sessionId" to Json.str(sessionId))

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): ReadyAckPayload = ReadyAckPayload(map.str("sessionId") ?: "")
    }
}

/** The SKILL_REQUEST payload. */
class SkillRequestPayload(
    val skillId: String,
    val params: Json.Obj,
    val requestId: String,
    val deadline: Instant
) {
    fun toMap(): Json.Obj = Json.obj(
        "skillId" to Json.str(skillId),
        "params" to params,
        "requestId" to Json.str(requestId),
        "deadline" to Json.str(Envelope.formatWireTime(deadline))
    )

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): SkillRequestPayload = SkillRequestPayload(
            skillId = map.str("skillId") ?: "",
            params = map.obj("params")?.objectValue ?: Json.Obj(linkedMapOf()),
            requestId = map.str("requestId") ?: "",
            deadline = Envelope.parseWireTime(map.str("deadline") ?: "") ?: Instant.EPOCH
        )
    }
}

/** The SKILL_RESPONSE payload. */
class SkillResponsePayload(
    val requestId: String,
    val result: Json.Obj?,
    val error: String,
    val completedAt: Instant
) {
    fun toMap(): Json.Obj {
        val fields = LinkedHashMap<String, Json>()
        fields["requestId"] = Json.str(requestId)
        // Go marshals a nil result as null and an empty map as {}, so
        // the wire form is the same either way.
        fields["result"] = result ?: Json.Null
        fields["error"] = Json.str(error)
        fields["completedAt"] = Json.str(Envelope.formatWireTime(completedAt))
        return Json.Obj(fields)
    }

    companion object {
        /** Reads the payload. */
        fun fromMap(map: Json.Obj): SkillResponsePayload = SkillResponsePayload(
            requestId = map.str("requestId") ?: "",
            result = map.obj("result")?.objectValue,
            error = map.str("error") ?: "",
            completedAt = Envelope.parseWireTime(map.str("completedAt") ?: "") ?: Instant.EPOCH
        )
    }
}
