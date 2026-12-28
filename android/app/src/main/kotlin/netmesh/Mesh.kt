package netmesh

import java.io.Closeable
import java.time.Duration
import java.time.Instant

/**
 * The options for a [Mesh].
 */
class MeshOptions(
    /** The agent's display name. */
    var name: String = "agent",
    /**
     * The skills the agent offers.
     *
     * They go on the card and in the announcement, and they are the
     * admission list: an empty list promises nothing, so nothing is
     * refused.
     */
    var capabilities: List<String> = emptyList(),
    /** The protocols the agent speaks. */
    var protocols: List<String> = listOf("netmesh/1"),
    /** How long a call may take. */
    var deadline: Duration = Duration.ofSeconds(30),
    /**
     * Pins the peer.
     *
     * The handshake learns the peer's identity from its signed card,
     * so it knows *who* is talking — but not whether it is who the
     * operator wanted. Setting this refuses any other peer.
     */
    var expectedPeer: String = "",
    /** The card to present. One is built from the options if this is null. */
    var card: AgentCard? = null,
    /**
     * How many connections the pool holds for one peer.
     *
     * Four by default. It is enough for an agent that fans work out to
     * a peer, and small enough that a mesh does not hold a pile of
     * sockets open.
     */
    var maxConnsPerPeer: Int = PoolDefaults.MAX_CONNS_PER_PEER,
    /**
     * How long an unused connection is kept.
     *
     * A minute by default. The handshake is the expensive part, so a
     * connection is worth keeping — but a mesh must not hold sockets
     * open for ever.
     */
    var idleTimeout: Duration = Duration.ofSeconds(PoolDefaults.IDLE_TIMEOUT_SECONDS),
    /**
     * Opens a fresh connection for every call and closes it afterwards
     * — what a mesh did before the pool.
     *
     * It costs a handshake per call, and it buys the forward secrecy
     * the pool gives up: a fresh session for every exchange.
     */
    var disablePool: Boolean = false,
    /**
     * The capability gate the mesh consults (SPEC §11.5).
     *
     * Leave it null and the mesh makes its own gate, and that gate is
     * disabled — so a mesh with no gate configured refuses nobody.
     * Either way the mesh records every peer's capabilities, from the
     * card the handshake verified.
     */
    var gate: CapabilityGate? = null
)

/**
 * What the mesh knows about a peer.
 */
class PeerInfo(
    val peerId: String,
    val address: String,
    val card: AgentCard?
)

/**
 * The NetMesh handle — the mobile, client-first shape of the Mesh
 * API.
 *
 * Two statements are the whole API:
 *
 * ```kotlin
 * val mesh = Mesh(KeyPair.generate(), card)
 * mesh.dial("10.0.0.7:7000", peerId)
 * val result = mesh.call(peerId, "summarise", params)
 * ```
 *
 * A phone is a bad place to *host* an agent — the background limits,
 * the battery, and the mDNS entitlement all argue against it — so
 * this SDK dials a peer it was given and calls a skill. It does not
 * advertise, and it does not listen persistently.
 *
 * The connections are pooled, like every other SDK's: a call takes a
 * connection out of the pool and puts it back when it is done, so
 * several calls to the same peer can be in flight at once, and a peer
 * that answers ten calls in a row sees one handshake rather than ten.
 */
class Mesh(
    /** The agent's keypair. */
    val keyPair: KeyPair,
    /** The agent's card. */
    val card: AgentCard,
    /** The mesh's options. */
    val options: MeshOptions = MeshOptions()
) : Closeable {

    private val peerLock = Object()
    private val peers = LinkedHashMap<String, PeerInfo>()
    private val pool = ConnectionPool(this)

    /**
     * The mesh's replay cache: the envelope ids the mesh has already
     * seen (SPEC §11.2).
     *
     * It is one cache for the mesh, not one per session. The pool holds
     * up to maxConnsPerPeer connections to the same peer, so a
     * per-session cache would let a captured envelope through once per
     * connection — the replay would be accepted again and again.
     */
    internal val cache = ReplayCache()

    /**
     * The mesh's capability gate (SPEC §11.5).
     *
     * It is the operator's gate when there is one, and a disabled gate
     * of its own otherwise.
     */
    val gate: CapabilityGate = options.gate ?: CapabilityGate()

    /** The peers the mesh has talked to. */
    fun peers(): List<PeerInfo> = synchronized(peerLock) { peers.values.toList() }

    /** What the mesh knows about a peer. */
    fun peer(peerId: String): PeerInfo? = synchronized(peerLock) { peers[peerId] }

    /**
     * Connects to a peer, verifies it, and remembers it.
     *
     * The peer's identity comes from its signed card, and the
     * handshake refuses a peer that is not the one that was asked for.
     *
     * The connection goes into the pool: the next call reuses it, so a
     * peer that answers a burst of calls sees one handshake rather
     * than one per call.
     */
    fun dial(address: String, peerId: String): SecureSession {
        // The peer is remembered first, so the pool can find its
        // address when it dials.
        remember(peerId, address, peer(peerId)?.card)
        val conn = pool.dial(peerId)
        // The handshake brought the peer's card, so the client knows
        // what the peer offers before it asks for anything.
        remember(peerId, address, conn.session.card)
        // What the peer offers, so the capability gate can ask. The
        // capabilities come from the peer's signed card, which the
        // handshake verified.
        conn.session.card?.let { peerCard ->
            gate.recordCapabilities(peerCard.agentId, peerCard.capabilities)
        }
        pool.adopt(conn)
        pool.release(conn, true)
        return conn.session
    }

    /**
     * Calls a skill on a peer and returns the result.
     *
     * The call is one request and one reply, correlated by the
     * request id: the reply to *this* request, not to another one
     * that happened to arrive first.
     */
    fun call(peerId: String, skill: String, params: Json.Obj = Json.Obj(linkedMapOf())): Json.Obj {
        val deadline = Instant.now().plus(options.deadline)
        val conn = pool.acquire(peerId, deadline)
        var used = false
        var healthy = false
        try {
            // The card is the ceiling: a peer that does not advertise
            // the skill has said it does not have it. An empty list
            // promises nothing, so nothing is refused.
            peer(peerId)?.card?.let { admitSkill(it, skill) }
            used = true
            val body = exchange(conn, peerId, skill, params)
            // The exchange worked, so the connection is good. A skill
            // that answered with an error is the peer's answer, not a
            // broken connection.
            healthy = true
            if (body.error.isNotEmpty()) {
                throw MeshException("mesh: the call failed: ${body.error}")
            }
            return body.result ?: Json.Obj(linkedMapOf())
        } finally {
            // A refusal never touched the connection, so it is still
            // good and goes back into the pool.
            pool.release(conn, healthy || !used)
        }
    }

    /**
     * Sends the request and reads the reply that answers it.
     */
    private fun exchange(
        conn: PooledConn,
        peerId: String,
        skill: String,
        params: Json.Obj
    ): SkillResponsePayload {
        val requestId = newId()
        val payload = SkillRequestPayload(skill, params, requestId, Instant.now()).toMap()
        val env = Envelope(
            type = MessageType.SKILL_REQUEST,
            version = PROTOCOL_VERSION,
            from = keyPair.peerId,
            to = peerId,
            sessionId = conn.session.sessionId,
            id = newId(),
            ts = Instant.now(),
            ttl = 0,
            appProtocol = "",
            appVersion = "",
            payload = payload,
            signature = ""
        )
        conn.session.send(env)
        // Read until the reply to this request comes back. Other
        // traffic on the same session is not this call's business.
        while (true) {
            val reply = conn.session.recv()
            if (reply.type != MessageType.SKILL_RESPONSE) continue
            val body = SkillResponsePayload.fromMap(reply.payload.objectValue ?: Json.Obj(linkedMapOf()))
            if (body.requestId != requestId) continue
            return body
        }
    }

    /**
     * How many connections the mesh holds to a peer: the idle ones and
     * the ones a call is using.
     *
     * It is the size of the pool for that peer.
     */
    fun connections(peerId: String): Int = pool.count(peerId)

    /**
     * How the mesh's replay cache is doing: how many envelopes it
     * refused as replays, how many it let through, and how many ids it
     * is holding.
     *
     * The cache is the mesh's, not a session's — a captured envelope is
     * refused the first time it is replayed, whichever connection it
     * arrives on.
     */
    fun replayStats(): ReplayStats = cache.stats()

    override fun close() {
        pool.close()
        synchronized(peerLock) { peers.clear() }
    }

    // ---- what the pool needs ----------------------------------------------

    /** The address the mesh knows for a peer, or null. */
    internal fun addressOf(peerId: String): String? = peer(peerId)?.address

    /**
     * Remembers a peer: its address, and the card the handshake
     * brought.
     */
    internal fun remember(peerId: String, address: String, peerCard: AgentCard?) {
        synchronized(peerLock) {
            val existing = peers[peerId]
            peers[peerId] = PeerInfo(peerId, address, peerCard ?: existing?.card)
        }
    }

    /** Forgets a peer — its address was stale. */
    internal fun forget(peerId: String) {
        synchronized(peerLock) { peers.remove(peerId) }
    }
}

/**
 * The problem with calling a skill that a card does not offer.
 *
 * The card is the ceiling: a peer that does not advertise a skill has
 * said it does not have it. An empty capability list promises nothing,
 * so there is nothing to check against and nothing to refuse.
 *
 * `whose` names the side of the call — "the peer" for the caller,
 * "this server" for the responder — so the message says who is
 * missing it.
 */
fun skillNotOffered(card: AgentCard, skill: String, whose: String): String? {
    val offered = card.capabilities
    if (offered.isEmpty()) return null
    if (offered.contains(skill)) return null
    return "mesh: $whose does not offer the skill \"$skill\"; it offers [${offered.sorted().joinToString(", ")}]"
}

/**
 * The client-side admission rule: the card is the ceiling.
 *
 * A peer that does not advertise a skill has said it does not have
 * it, so calling it is refused before the request goes out. An empty
 * capability list promises nothing, so nothing is refused.
 */
fun admitSkill(card: AgentCard, skill: String) {
    val problem = skillNotOffered(card, skill, "the peer")
    if (problem != null) throw MeshException(problem)
}

/** Raised when a mesh operation fails. */
class MeshException(message: String) : Exception(message)
