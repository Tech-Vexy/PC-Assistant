package netmesh

import java.security.SecureRandom
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

/**
 * The agent card — SPEC §5.
 *
 * The card is the agent's signed identity: who it is, what it can
 * do, and how to reach it. It goes on the wire in the HELLO and the
 * WELCOME, and it is what a peer verifies before it talks.
 *
 * The wire form and the canonical form have to agree — the canonical
 * form is what the signature covers, and the other SDKs canonicalise
 * what they receive. The card is built as a map once, and both
 * forms come out of that one map.
 */
data class AgentCard(
    val version: String,
    val agentId: String,
    val publicKey: String,
    val displayName: String,
    val organization: String,
    val capabilities: List<String>,
    val supportedProtocols: List<String>,
    val endpoints: List<String>,
    val createdAt: Instant,
    val expiresAt: Instant,
    val nonce: String,
    val signature: String
) {

    /** The card as a JSON object — the wire form. */
    fun toMap(): Json.Obj {
        val fields = LinkedHashMap<String, Json>()
        fields["version"] = Json.str(version)
        fields["agentId"] = Json.str(agentId)
        fields["publicKey"] = Json.str(publicKey)
        fields["displayName"] = Json.str(displayName)
        fields["capabilities"] = Json.arrOfStrings(capabilities)
        fields["supportedProtocols"] = Json.arrOfStrings(supportedProtocols)
        fields["endpoints"] = Json.arrOfStrings(endpoints)
        fields["createdAt"] = Json.str(formatCardTime(createdAt))
        fields["expiresAt"] = Json.str(formatCardTime(expiresAt))
        fields["nonce"] = Json.str(nonce)
        if (organization.isNotEmpty()) fields["organization"] = Json.str(organization)
        fields["signature"] = Json.str(signature)
        return Json.Obj(fields)
    }

    /** The card without its signature — the bytes that get signed. */
    fun toSigningMap(): Json.Obj {
        val fields = LinkedHashMap<String, Json>()
        fields["version"] = Json.str(version)
        fields["agentId"] = Json.str(agentId)
        fields["publicKey"] = Json.str(publicKey)
        fields["displayName"] = Json.str(displayName)
        fields["capabilities"] = Json.arrOfStrings(capabilities)
        fields["supportedProtocols"] = Json.arrOfStrings(supportedProtocols)
        fields["endpoints"] = Json.arrOfStrings(endpoints)
        fields["createdAt"] = Json.str(formatCardTime(createdAt))
        fields["expiresAt"] = Json.str(formatCardTime(expiresAt))
        fields["nonce"] = Json.str(nonce)
        if (organization.isNotEmpty()) fields["organization"] = Json.str(organization)
        return Json.Obj(fields)
    }

    /** The wire bytes of the card. */
    fun toBytes(): ByteArray = JsonWriter.bytes(toMap())

    /**
     * Checks the card.
     *
     * The signature, the expiry, the agent id against the public key,
     * and the version — everything a peer needs before it trusts the
     * card.
     */
    fun verify(now: Instant = Instant.now()): String? {
        val publicKeyBytes = publicKey.unhex()
            ?: return "identity: bad publicKey hex"
        if (publicKeyBytes.size != 32) return "identity: publicKey wrong size"
        if (agentId != publicKeyBytes.hex()) return "identity: agentId != hex(publicKey)"
        if (version != "1") return "identity: unsupported card version \"$version\""
        if (now.isAfter(expiresAt)) return "identity: card expired"
        if (!createdAt.isBefore(expiresAt)) return "identity: createdAt >= expiresAt"
        if (displayName.isEmpty()) return "identity: missing displayName"
        val signatureBytes = signature.unhex()
            ?: return "identity: bad signature hex"
        val canonical = Canonical.bytes(toSigningMap())
        if (!verifyEd25519(publicKeyBytes, canonical, signatureBytes)) {
            return "identity: signature verification failed"
        }
        return null
    }

    /** SHA-256 of the public key, hex — SPEC §5.5. */
    fun cardFeedKey(): String = sha256(publicKey.unhex() ?: ByteArray(0)).hex()

    companion object {
        /** The card's timestamp format: exactly three fractional digits, always UTC. */
        private val TIME_FORMAT: DateTimeFormatter =
            DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)

        /** Formats a timestamp the way the card does. */
        fun formatCardTime(instant: Instant): String = TIME_FORMAT.format(instant)

        /** Parses a card timestamp. */
        fun parseCardTime(text: String): Instant? = runCatching {
            java.time.LocalDateTime.parse(text.removeSuffix("Z"), DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS"))
                .toInstant(ZoneOffset.UTC)
        }.getOrNull()

        /** Builds a card from its wire form. */
        fun fromMap(map: Json.Obj): AgentCard {
            val created = parseCardTime(map.str("createdAt") ?: "") ?: Instant.EPOCH
            val expires = parseCardTime(map.str("expiresAt") ?: "") ?: Instant.EPOCH
            return AgentCard(
                version = map.str("version") ?: "",
                agentId = map.str("agentId") ?: "",
                publicKey = map.str("publicKey") ?: "",
                displayName = map.str("displayName") ?: "",
                organization = map.str("organization") ?: "",
                capabilities = map.strings("capabilities") ?: emptyList(),
                supportedProtocols = map.strings("supportedProtocols") ?: emptyList(),
                endpoints = map.strings("endpoints") ?: emptyList(),
                createdAt = created,
                expiresAt = expires,
                nonce = map.str("nonce") ?: "",
                signature = map.str("signature") ?: ""
            )
        }

        /** Builds a card from its wire bytes. */
        fun fromBytes(bytes: ByteArray): AgentCard {
            val parsed = JsonParser.parse(bytes)
            val map = parsed.objectValue ?: throw IllegalArgumentException("the card is not a JSON object")
            return fromMap(map)
        }
    }
}

/**
 * The options for a new agent card.
 *
 * The lists are sorted before signing — that is what makes the
 * canonical bytes agree across the SDKs.
 */
class CardOpts(
    var displayName: String = "agent",
    var organization: String = "",
    var capabilities: List<String> = emptyList(),
    var supportedProtocols: List<String> = listOf("netmesh/1"),
    var endpoints: List<String> = emptyList(),
    var ttlSeconds: Long = 30L * 24 * 60 * 60
) {
    fun withDisplayName(value: String): CardOpts { displayName = value; return this }
    fun withOrganization(value: String): CardOpts { organization = value; return this }
    fun withCapabilities(value: List<String>): CardOpts { capabilities = value; return this }
    fun withSupportedProtocols(value: List<String>): CardOpts { supportedProtocols = value; return this }
    fun withEndpoints(value: List<String>): CardOpts { endpoints = value; return this }
    fun withTtlSeconds(value: Long): CardOpts { ttlSeconds = value; return this }
}

/**
 * Builds and signs a fresh agent card.
 *
 * The nonce is 16 random bytes, hex-encoded, and the card's lifetime
 * defaults to 30 days.
 */
fun newAgentCard(keyPair: KeyPair, opts: CardOpts = CardOpts()): AgentCard {
    val now = Instant.now()
    val nonce = ByteArray(16)
    SecureRandom().nextBytes(nonce)
    val card = AgentCard(
        version = "1",
        agentId = keyPair.peerId,
        publicKey = keyPair.publicKey.hex(),
        displayName = if (opts.displayName.isEmpty()) "agent" else opts.displayName,
        organization = opts.organization,
        capabilities = opts.capabilities.sorted(),
        supportedProtocols = opts.supportedProtocols.sorted(),
        endpoints = opts.endpoints.sorted(),
        createdAt = now,
        expiresAt = now.plusSeconds(opts.ttlSeconds),
        nonce = nonce.hex(),
        signature = ""
    )
    val signature = keyPair.sign(Canonical.bytes(card.toSigningMap())).hex()
    return AgentCard(
        version = card.version,
        agentId = card.agentId,
        publicKey = card.publicKey,
        displayName = card.displayName,
        organization = card.organization,
        capabilities = card.capabilities,
        supportedProtocols = card.supportedProtocols,
        endpoints = card.endpoints,
        createdAt = card.createdAt,
        expiresAt = card.expiresAt,
        nonce = card.nonce,
        signature = signature
    )
}

/**
 * Signs a card-shaped map: the canonical bytes with the signature
 * field omitted, and the hex signature put back in.
 */
fun signCanonical(keyPair: KeyPair, value: Json.Obj, signatureField: String): Json.Obj {
    val fields = LinkedHashMap<String, Json>()
    for ((key, item) in value.fields) {
        if (key != signatureField) fields[key] = item
    }
    val signature = keyPair.sign(Canonical.bytes(Json.Obj(fields))).hex()
    fields[signatureField] = Json.str(signature)
    return Json.Obj(fields)
}
