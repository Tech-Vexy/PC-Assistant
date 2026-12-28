// NetMesh v1.27 — the netmesh-ftp app-protocol profile (Kotlin).
//
// Parity with Go pkg/ftp/ftp.go, TypeScript ts/src/ftp.ts, Python
// py/src/netmesh/ftp.py and Rust rs/src/ftp.rs.
//
// The wire format is the important part: the Go implementation is the
// source of truth, and this file must produce the same JSON for the
// same inputs.
//
//   - `Chunk.data` is Go's `[]byte`, which Go's encoding/json renders
//     as a base64 string. So `data` is a base64 string here too.
//   - Go's `omitempty` does NOT omit a time.Time, so `modifiedAt` and
//     `expiresAt` are always present on the wire. The zero time
//     marshals as "0001-01-01T00:00:00Z".
//   - Go's time.Time marshals with RFC3339Nano, which drops the
//     trailing zeros in the fractional part.
//
// The SDK has no dependencies, so SHA-256 and base64 come from the
// platform.

package netmesh.appproto

import netmesh.Envelope
import netmesh.Json
import netmesh.base64
import netmesh.hex
import netmesh.objectValue
import netmesh.sha256
import netmesh.stringValue
import netmesh.unbase64

/**
 * The NetMesh File Transfer Protocol profile.
 *
 * The transfer is a manifest, an offer, an accept, a window of
 * chunks, and a complete. The chunks are checksum-verified, so a
 * truncated or altered file is caught rather than delivered.
 */
object FtpProfile {

    /** The value of `Envelope.appProtocol` for these payloads. */
    const val PROTOCOL_NAME = "netmesh-ftp"

    /** The protocol version this profile targets. */
    const val CURRENT_VERSION = "1.0"

    /** The `ftp.offer` envelope type. */
    const val TYPE_OFFER = "ftp.offer"

    /** The `ftp.accept` envelope type. */
    const val TYPE_ACCEPT = "ftp.accept"

    /** The `ftp.reject` envelope type. */
    const val TYPE_REJECT = "ftp.reject"

    /** The `ftp.chunk` envelope type. */
    const val TYPE_CHUNK = "ftp.chunk"

    /** The `ftp.ack` envelope type. */
    const val TYPE_ACK = "ftp.ack"

    /** The `ftp.complete` envelope type. */
    const val TYPE_COMPLETE = "ftp.complete"

    /** The `ftp.cancel` envelope type. */
    const val TYPE_CANCEL = "ftp.cancel"

    /** The file is too large for the policy. */
    const val CODE_TOO_LARGE = "too_large"

    /** The name is not allowed. */
    const val CODE_BAD_NAME = "bad_name"

    /** The manifest does not describe a usable file. */
    const val CODE_BAD_MANIFEST = "bad_manifest"

    /** The offer expired before it was accepted. */
    const val CODE_EXPIRED = "expired"

    /** The policy refuses the transfer. */
    const val CODE_POLICY = "policy"

    /** The peer speaks another version of the protocol. */
    const val CODE_UNSUPPORTED_VERSION = "unsupported_version"

    /** The transfer failed on our side. */
    const val CODE_INTERNAL = "internal"

    /** The default chunk size, in bytes. */
    const val DEFAULT_CHUNK_SIZE = 64 * 1024

    /** The default number of chunks in flight. */
    const val DEFAULT_WINDOW = 4

    /** The longest a file name may be. */
    const val MAX_NAME_LENGTH = 255

    /** Go's zero time, as Go's time.Time marshals it. */
    const val ZERO_TIME = "0001-01-01T00:00:00Z"

    /** The manifest: what is being transferred. */
    data class Manifest(
        val transferId: String,
        val name: String,
        val size: Long,
        val sha256: String,
        val chunkSize: Int,
        val chunkCount: Int,
        val mimeType: String = "",
        val modifiedAt: String = "",
        val meta: Map<String, String> = emptyMap()
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj {
            val fields = LinkedHashMap<String, Json>()
            fields["transferId"] = Json.str(transferId)
            fields["name"] = Json.str(name)
            fields["size"] = Json.num(size)
            fields["sha256"] = Json.str(sha256)
            fields["chunkSize"] = Json.num(chunkSize)
            fields["chunkCount"] = Json.num(chunkCount)
            if (mimeType.isNotEmpty()) fields["mimeType"] = Json.str(mimeType)
            // Go's omitempty does not drop a time.Time.
            fields["modifiedAt"] = Json.str(if (modifiedAt.isEmpty()) ZERO_TIME else modifiedAt)
            if (meta.isNotEmpty()) {
                val metaFields = LinkedHashMap<String, Json>()
                for ((key, value) in meta.entries.sortedBy { it.key }) metaFields[key] = Json.str(value)
                fields["meta"] = Json.Obj(metaFields)
            }
            return Json.Obj(fields)
        }

        companion object {
            /** Reads the manifest from the wire. */
            fun fromJson(value: Json): Manifest {
                val fields = value.objectValue?.fields ?: return Manifest("", "", 0, "", 0, 0)
                val meta = LinkedHashMap<String, String>()
                fields["meta"]?.objectValue?.fields?.forEach { (key, item) ->
                    meta[key] = item.stringValue ?: ""
                }
                return Manifest(
                    transferId = fields["transferId"]?.stringValue ?: "",
                    name = fields["name"]?.stringValue ?: "",
                    size = (fields["size"] as? Json.Num)?.text?.toLongOrNull() ?: 0,
                    sha256 = fields["sha256"]?.stringValue ?: "",
                    chunkSize = (fields["chunkSize"] as? Json.Num)?.text?.toIntOrNull() ?: 0,
                    chunkCount = (fields["chunkCount"] as? Json.Num)?.text?.toIntOrNull() ?: 0,
                    mimeType = fields["mimeType"]?.stringValue ?: "",
                    modifiedAt = fields["modifiedAt"]?.stringValue ?: "",
                    meta = meta
                )
            }
        }
    }

    /** The offer: the manifest and the terms. */
    data class Offer(
        val manifest: Manifest,
        val resumeFrom: Long = 0,
        val window: Int = 0,
        val expiresAt: String = ""
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj {
            val fields = LinkedHashMap<String, Json>()
            fields["manifest"] = manifest.toJson()
            if (resumeFrom != 0L) fields["resumeFrom"] = Json.num(resumeFrom)
            if (window != 0) fields["window"] = Json.num(window)
            // Go's omitempty does not drop a time.Time.
            fields["expiresAt"] = Json.str(if (expiresAt.isEmpty()) ZERO_TIME else expiresAt)
            return Json.Obj(fields)
        }

        companion object {
            /** Reads the offer from the wire. */
            fun fromJson(value: Json): Offer {
                val fields = value.objectValue?.fields ?: return Offer(Manifest("", "", 0, "", 0, 0))
                return Offer(
                    manifest = Manifest.fromJson(fields["manifest"] ?: Json.Null),
                    resumeFrom = (fields["resumeFrom"] as? Json.Num)?.text?.toLongOrNull() ?: 0,
                    window = (fields["window"] as? Json.Num)?.text?.toIntOrNull() ?: 0,
                    expiresAt = fields["expiresAt"]?.stringValue ?: ""
                )
            }
        }
    }

    /** The accept: the terms the receiver agreed to. */
    data class Accept(
        val transferId: String,
        val resumeFrom: Long = 0,
        val window: Int = 0
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj {
            val fields = LinkedHashMap<String, Json>()
            fields["transferId"] = Json.str(transferId)
            if (resumeFrom != 0L) fields["resumeFrom"] = Json.num(resumeFrom)
            if (window != 0) fields["window"] = Json.num(window)
            return Json.Obj(fields)
        }

        companion object {
            /** Reads the accept from the wire. */
            fun fromJson(value: Json): Accept {
                val fields = value.objectValue?.fields ?: return Accept("")
                return Accept(
                    transferId = fields["transferId"]?.stringValue ?: "",
                    resumeFrom = (fields["resumeFrom"] as? Json.Num)?.text?.toLongOrNull() ?: 0,
                    window = (fields["window"] as? Json.Num)?.text?.toIntOrNull() ?: 0
                )
            }
        }
    }

    /** The reject: why the transfer was refused. */
    data class Reject(
        val transferId: String,
        val reason: String,
        val code: String = ""
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj {
            val fields = LinkedHashMap<String, Json>()
            fields["transferId"] = Json.str(transferId)
            fields["reason"] = Json.str(reason)
            if (code.isNotEmpty()) fields["code"] = Json.str(code)
            return Json.Obj(fields)
        }

        companion object {
            /** Reads the reject from the wire. */
            fun fromJson(value: Json): Reject {
                val fields = value.objectValue?.fields ?: return Reject("", "")
                return Reject(
                    transferId = fields["transferId"]?.stringValue ?: "",
                    reason = fields["reason"]?.stringValue ?: "",
                    code = fields["code"]?.stringValue ?: ""
                )
            }
        }
    }

    /** One chunk of the file. */
    data class Chunk(
        val transferId: String,
        val index: Int,
        val offset: Long,
        /** The base64-encoded chunk bytes. */
        val data: String,
        val sha256: String,
        val last: Boolean = false
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj {
            val fields = LinkedHashMap<String, Json>()
            fields["transferId"] = Json.str(transferId)
            fields["index"] = Json.num(index)
            fields["offset"] = Json.num(offset)
            fields["data"] = Json.str(data)
            fields["sha256"] = Json.str(sha256)
            if (last) fields["last"] = Json.bool(true)
            return Json.Obj(fields)
        }

        companion object {
            /** Reads the chunk from the wire. */
            fun fromJson(value: Json): Chunk {
                val fields = value.objectValue?.fields ?: return Chunk("", 0, 0, "", "")
                return Chunk(
                    transferId = fields["transferId"]?.stringValue ?: "",
                    index = (fields["index"] as? Json.Num)?.text?.toIntOrNull() ?: 0,
                    offset = (fields["offset"] as? Json.Num)?.text?.toLongOrNull() ?: 0,
                    data = fields["data"]?.stringValue ?: "",
                    sha256 = fields["sha256"]?.stringValue ?: "",
                    last = (fields["last"] as? Json.Bool)?.value ?: false
                )
            }
        }
    }

    /** The ack: what the receiver has so far. */
    data class Ack(
        val transferId: String,
        val received: Int,
        val resumeFrom: Long = 0,
        val window: Int = 0,
        val completed: Boolean = false,
        val sha256: String = ""
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj {
            val fields = LinkedHashMap<String, Json>()
            fields["transferId"] = Json.str(transferId)
            fields["received"] = Json.num(received)
            if (resumeFrom != 0L) fields["resumeFrom"] = Json.num(resumeFrom)
            if (window != 0) fields["window"] = Json.num(window)
            if (completed) fields["completed"] = Json.bool(true)
            if (sha256.isNotEmpty()) fields["sha256"] = Json.str(sha256)
            return Json.Obj(fields)
        }

        companion object {
            /** Reads the ack from the wire. */
            fun fromJson(value: Json): Ack {
                val fields = value.objectValue?.fields ?: return Ack("", 0)
                return Ack(
                    transferId = fields["transferId"]?.stringValue ?: "",
                    received = (fields["received"] as? Json.Num)?.text?.toIntOrNull() ?: 0,
                    resumeFrom = (fields["resumeFrom"] as? Json.Num)?.text?.toLongOrNull() ?: 0,
                    window = (fields["window"] as? Json.Num)?.text?.toIntOrNull() ?: 0,
                    completed = (fields["completed"] as? Json.Bool)?.value ?: false,
                    sha256 = fields["sha256"]?.stringValue ?: ""
                )
            }
        }
    }

    /** The complete: the transfer is done, and here is the checksum. */
    data class Complete(
        val transferId: String,
        val size: Long,
        val sha256: String
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj = Json.Obj(
            linkedMapOf(
                "transferId" to Json.str(transferId),
                "size" to Json.num(size),
                "sha256" to Json.str(sha256)
            )
        )

        companion object {
            /** Reads the complete from the wire. */
            fun fromJson(value: Json): Complete {
                val fields = value.objectValue?.fields ?: return Complete("", 0, "")
                return Complete(
                    transferId = fields["transferId"]?.stringValue ?: "",
                    size = (fields["size"] as? Json.Num)?.text?.toLongOrNull() ?: 0,
                    sha256 = fields["sha256"]?.stringValue ?: ""
                )
            }
        }
    }

    /** The cancel: the transfer is off. */
    data class Cancel(
        val transferId: String,
        val reason: String = ""
    ) {
        /** The wire form. */
        fun toJson(): Json.Obj {
            val fields = LinkedHashMap<String, Json>()
            fields["transferId"] = Json.str(transferId)
            if (reason.isNotEmpty()) fields["reason"] = Json.str(reason)
            return Json.Obj(fields)
        }

        companion object {
            /** Reads the cancel from the wire. */
            fun fromJson(value: Json): Cancel {
                val fields = value.objectValue?.fields ?: return Cancel("")
                return Cancel(
                    transferId = fields["transferId"]?.stringValue ?: "",
                    reason = fields["reason"]?.stringValue ?: ""
                )
            }
        }
    }

    /** The limits a receiver enforces. */
    class Limits(
        val maxFileSize: Long = 4L * 1024 * 1024 * 1024,
        val maxChunkSize: Int = 1024 * 1024,
        val maxNameLength: Int = MAX_NAME_LENGTH,
        val maxWindow: Int = 64,
        val defaultWindow: Int = DEFAULT_WINDOW,
        val defaultChunkSize: Int = DEFAULT_CHUNK_SIZE
    )

    /** The default limits. */
    fun defaultLimits(): Limits = Limits()

    /** Wraps an offer in an envelope. */
    fun offerEnvelope(
        self: String,
        to: String,
        manifest: Manifest,
        resumeFrom: Long = 0,
        window: Int = 0,
        expiresAt: String = ""
    ): Envelope {
        val offer = Offer(manifest, resumeFrom, window, expiresAt)
        return wrapProfile(self, to, TYPE_OFFER, PROTOCOL_NAME, CURRENT_VERSION, offer.toJson())
    }

    /** Wraps an accept in an envelope. */
    fun acceptEnvelope(
        self: String,
        to: String,
        transferId: String,
        resumeFrom: Long = 0,
        window: Int = 0
    ): Envelope {
        val accept = Accept(transferId, resumeFrom, window)
        return wrapProfile(self, to, TYPE_ACCEPT, PROTOCOL_NAME, CURRENT_VERSION, accept.toJson())
    }

    /** Wraps a reject in an envelope. */
    fun rejectEnvelope(self: String, to: String, transferId: String, reason: String, code: String = ""): Envelope {
        val reject = Reject(transferId, reason, code)
        return wrapProfile(self, to, TYPE_REJECT, PROTOCOL_NAME, CURRENT_VERSION, reject.toJson())
    }

    /** Wraps a chunk in an envelope. */
    fun chunkEnvelope(self: String, to: String, chunk: Chunk): Envelope =
        wrapProfile(self, to, TYPE_CHUNK, PROTOCOL_NAME, CURRENT_VERSION, chunk.toJson())

    /** Wraps an ack in an envelope. */
    fun ackEnvelope(self: String, to: String, ack: Ack): Envelope =
        wrapProfile(self, to, TYPE_ACK, PROTOCOL_NAME, CURRENT_VERSION, ack.toJson())

    /** Wraps a complete in an envelope. */
    fun completeEnvelope(self: String, to: String, transferId: String, size: Long, sha256: String): Envelope {
        val complete = Complete(transferId, size, sha256)
        return wrapProfile(self, to, TYPE_COMPLETE, PROTOCOL_NAME, CURRENT_VERSION, complete.toJson())
    }

    /** Wraps a cancel in an envelope. */
    fun cancelEnvelope(self: String, to: String, transferId: String, reason: String = ""): Envelope {
        val cancel = Cancel(transferId, reason)
        return wrapProfile(self, to, TYPE_CANCEL, PROTOCOL_NAME, CURRENT_VERSION, cancel.toJson())
    }

    /** The offer in an envelope. */
    fun parseOffer(env: Envelope): Offer = Offer.fromJson(payloadOf(env, TYPE_OFFER))

    /** The accept in an envelope. */
    fun parseAccept(env: Envelope): Accept = Accept.fromJson(payloadOf(env, TYPE_ACCEPT))

    /** The reject in an envelope. */
    fun parseReject(env: Envelope): Reject = Reject.fromJson(payloadOf(env, TYPE_REJECT))

    /** The chunk in an envelope. */
    fun parseChunk(env: Envelope): Chunk = Chunk.fromJson(payloadOf(env, TYPE_CHUNK))

    /** The ack in an envelope. */
    fun parseAck(env: Envelope): Ack = Ack.fromJson(payloadOf(env, TYPE_ACK))

    /** The complete in an envelope. */
    fun parseComplete(env: Envelope): Complete = Complete.fromJson(payloadOf(env, TYPE_COMPLETE))

    /** The cancel in an envelope. */
    fun parseCancel(env: Envelope): Cancel = Cancel.fromJson(payloadOf(env, TYPE_CANCEL))

    private fun payloadOf(env: Envelope, expectedType: String): Json {
        val problem = checkProfile(env, expectedType, PROTOCOL_NAME)
        if (problem != null) throw ProfileException(problem)
        return env.payload
    }

    /** How many chunks a file of this size needs. */
    fun chunkCountFor(size: Long, chunkSize: Int): Int {
        if (chunkSize <= 0) return 0
        return ((size + chunkSize - 1) / chunkSize).toInt()
    }

    /** The chunk size to use, given what the sender prefers. */
    fun chunkSizeFor(size: Long, preferred: Int, maxSize: Int): Int {
        var chunk = if (preferred > 0) preferred else DEFAULT_CHUNK_SIZE
        if (chunk > maxSize) chunk = maxSize
        if (size > 0 && size < chunk) chunk = size.toInt()
        if (chunk <= 0) chunk = 1
        return chunk
    }

    /** Builds a manifest for a file. */
    fun buildManifest(
        transferId: String,
        name: String,
        size: Long,
        sha256: String,
        chunkSize: Int,
        mimeType: String = "",
        modifiedAt: String = ""
    ): Manifest = Manifest(
        transferId = transferId,
        name = name,
        size = size,
        sha256 = sha256,
        chunkSize = chunkSize,
        chunkCount = chunkCountFor(size, chunkSize),
        mimeType = mimeType,
        modifiedAt = modifiedAt
    )

    /** The problem with a manifest, or null when it is fine. */
    fun validateManifest(manifest: Manifest, limits: Limits = defaultLimits()): String? {
        if (manifest.name.isEmpty()) return "the manifest has no name"
        if (manifest.name.length > limits.maxNameLength) {
            return "the name is longer than ${limits.maxNameLength} characters"
        }
        if (manifest.name.contains('/') || manifest.name.contains('\\') || manifest.name.contains("..")) {
            return "the name has a path in it"
        }
        if (manifest.size < 0) return "the size is negative"
        if (manifest.size > limits.maxFileSize) {
            return "the file is larger than ${limits.maxFileSize} bytes"
        }
        if (manifest.chunkSize <= 0) return "the chunk size is not positive"
        if (manifest.chunkSize > limits.maxChunkSize) {
            return "the chunk size is larger than ${limits.maxChunkSize}"
        }
        val expected = chunkCountFor(manifest.size, manifest.chunkSize)
        if (manifest.chunkCount != expected) {
            return "the chunk count is $expected, not ${manifest.chunkCount}"
        }
        return null
    }

    /** The name to use on disk: no path, no control characters. */
    fun sanitizeName(name: String): String {
        val trimmed = name.trim().substringAfterLast('/').substringAfterLast('\\')
        val cleaned = trimmed.filter { it.isLetterOrDigit() || it in "._-" }
        if (cleaned.isEmpty()) throw ProfileException("ftp: the name has nothing usable in it")
        if (cleaned.length > MAX_NAME_LENGTH) return cleaned.substring(0, MAX_NAME_LENGTH)
        return cleaned
    }

    /** The SHA-256 of the bytes, hex. */
    fun hashBytes(data: ByteArray): String = sha256(data).hex()

    /** The SHA-256 of the bytes, base64 — the chunk wire form. */
    fun hashBytesBase64(data: ByteArray): String = sha256(data).base64()

    /** The base64 of the bytes. */
    fun base64Encode(data: ByteArray): String = data.base64()

    /** The bytes of a base64 string. */
    fun base64Decode(text: String): ByteArray? = try {
        text.unbase64()
    } catch (e: Exception) {
        null
    }
}
