package netmesh

import java.io.Closeable
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.time.Duration
import java.time.Instant
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * A request that arrived on a session this server accepted.
 */
class Request(
    /** The peer id of the caller. */
    val peer: String,
    /** The skill id that was asked for. */
    val skill: String,
    /** The parameters. */
    val params: Json.Obj,
    /** The id to echo in the reply. */
    val requestId: String,
    /** The session the request arrived on. */
    val sessionId: String,
    /**
     * When the caller stops waiting.
     *
     * It is null when the caller did not say, and a deadline that has
     * already passed is a deadline that has passed: the handler is
     * told, because a handler that is about to be ignored should know
     * it.
     */
    val deadline: Instant?
) {
    /** Whether the deadline has passed. */
    fun expired(): Boolean {
        val until = deadline ?: return false
        return !Instant.now().isBefore(until)
    }
}

/**
 * The handler that answers a request.
 *
 * It returns the result. Throwing is the error answer: the peer is
 * told what went wrong, and the connection stays good — a request
 * that failed is not a broken request.
 */
fun interface SkillHandler {
    @Throws(Exception::class)
    fun handle(request: Request): Json.Obj
}

/**
 * The options for a [Server].
 */
class ServerOptions(
    /** The address to bind. */
    var host: String = "0.0.0.0",
    /**
     * The port to bind.
     *
     * Zero picks a free one, so a caller that does not care about the
     * port can ask for zero and learn which one was chosen.
     */
    var port: Int = 7000,
    /** How long a call may take. */
    var deadline: Duration = Duration.ofSeconds(30),
    /**
     * Pins the peer.
     *
     * A peer that is not the expected one is refused during the
     * handshake, so it never gets a session at all.
     */
    var expectedPeer: String = "",
    /**
     * The policy hook — the floor under the card.
     *
     * It returns null to allow a call, or a reason to refuse it. It
     * can refuse any call, but it cannot widen what the card allows:
     * the card is checked first, and the authorizer is consulted
     * second.
     */
    var authorize: ((peer: String, skill: String) -> String?)? = null,
    /** Called when a connection dies or a handler throws. */
    var onError: ((Throwable) -> Unit)? = null,
    /**
     * Whether the server advertises itself over DNS-SD.
     *
     * It is off by default, and it is off for the reason the Kotlin SDK
     * is client-first: a phone that advertises itself is a phone that
     * wakes itself up. iOS needs the multicast entitlement, and
     * Android's Doze drops the multicast lock — so the advertising is
     * a decision, not a default.
     *
     * When it is on, the server announces itself on the mDNS group
     * with the RFC 6762 rules: it probes for its name first, it
     * announces what it won, it defends the name, and it says goodbye
     * when the server closes.
     */
    var advertise: Boolean = false,
    /**
     * The address to publish in the advertisement.
     *
     * It is empty when the server is not told, and then the address of
     * the host's outbound interface is published — the one a peer on
     * the LAN would actually be able to dial.
     */
    var advertiseAddress: String = "",
    /**
     * Called when the responder hears another agent on the LAN.
     *
     * The hook is given the peer id and the address as "host:port" —
     * the address a peer can actually dial. That is how a peer table
     * fills itself: the announcement the responder hears is the peer.
     */
    /**
     * The capability gate the server consults before it dispatches an
     * envelope (SPEC §11.5).
     *
     * Leave it null and the server makes its own gate, and that gate is
     * disabled — so a server with no gate configured refuses nobody.
     * Either way the server records every peer's capabilities, from the
     * card the handshake verified, so a gate that is switched on later
     * has something to work with.
     */
    var gate: CapabilityGate? = null,
    var onPeer: ((peer: String, address: String) -> Unit)? = null
)

/**
 * The NetMesh server — the other half of the client-first SDK.
 *
 * A phone is a bad place to *host* an agent, so the v1.26 shape of this
 * SDK was a dialer: connect to a peer you were given, call a skill.
 * But a phone is also a perfectly good place to *answer* a call, and
 * the dispatcher that does it is the same one the other four SDKs run.
 * So the server lives here, beside the client, and shares its
 * handshake, its session and its envelope code.
 *
 * ```kotlin
 * val card = newAgentCard(keyPair, CardOpts().withCapabilities(listOf("summarise")))
 * val server = Server(keyPair, card) { request ->
 *     Json.obj("summary" to Json.str(summarise(request.params)))
 * }
 * server.start()
 * ```
 *
 * The server binds a TCP socket. Whether it advertises itself is a
 * decision: `ServerOptions.advertise` turns the DNS-SD responder on,
 * and it is off by default — a phone that advertises itself is a
 * phone that wakes itself up.
 */
class Server(
    /** The agent's keypair. */
    val keyPair: KeyPair,
    /**
     * The agent's card.
     *
     * The card is the ceiling: the server answers the skills the card
     * advertises and refuses the rest. A card that advertises nothing
     * has promised nothing, so there is no ceiling to enforce.
     */
    val card: AgentCard,
    /** The server's options. */
    val options: ServerOptions = ServerOptions(),
    /** The handler that answers the requests. */
    val handler: SkillHandler? = null
) : Closeable {

    private val running = AtomicBoolean(false)

    /**
     * The server's replay cache: the envelope ids the server has
     * already seen (SPEC §11.2).
     *
     * It is one cache for the server, not one per session. The server
     * holds several connections to the same peer, so a per-session
     * cache would let a captured envelope through once per connection —
     * the replay would be accepted again and again.
     */
    private val cache = ReplayCache()

    /**
     * The server's capability gate (SPEC §11.5).
     *
     * It is the operator's gate when there is one, and a disabled gate
     * of its own otherwise.
     */
    val gate: CapabilityGate = options.gate ?: CapabilityGate()

    private var listener: ServerSocket? = null
    private val connections = Collections.synchronizedList(mutableListOf<Socket>())
    private val workers = Collections.synchronizedList(mutableListOf<Thread>())
    private var mdns: MdnsResponder? = null

    /**
     * The dispatcher: it turns an incoming request into a call of the
     * handler and the reply back.
     *
     * It is public because a server is not the only thing that can
     * produce a session — a Bluetooth or a USB transport would hand
     * its sessions to the same dispatcher.
     */
    val dispatcher = Dispatcher(this)

    /**
     * Binds the listening socket without serving yet.
     *
     * Binding separately is what lets a caller learn the port before
     * the server starts, which matters when the port was zero.
     */
    fun bind(): ServerSocket {
        val socket = ServerSocket()
        socket.reuseAddress = true
        socket.bind(InetSocketAddress(options.host, options.port))
        listener = socket
        running.set(true)
        return socket
    }

    /** The port the server is listening on, or zero when it is not. */
    fun port(): Int = listener?.localPort ?: 0

    /**
     * Serves until the server is closed.
     *
     * It blocks, so the caller gives the thread to the mesh.
     */
    fun serve() {
        val socket = bind()
        acceptLoop(socket)
    }

    /**
     * Serves in the background and returns the port it bound.
     *
     * The thread is a daemon: it does not keep the process alive.
     */
    fun start(): Int {
        val socket = bind()
        val thread = Thread { acceptLoop(socket) }
        thread.isDaemon = true
        thread.name = "netmesh-server"
        workers.add(thread)
        thread.start()
        if (options.advertise) startResponder(socket.localPort)
        return socket.localPort
    }

    /**
     * The DNS-SD responder, when the server advertises itself.
     *
     * It is null when the server does not advertise, or before it has
     * started.
     */
    fun responder(): MdnsResponder? = mdns

    /**
     * Starts the DNS-SD responder for this server.
     *
     * The responder announces the server's own port, under the
     * server's own identity: the peer id, the capabilities and the
     * protocols all come from the card, so what the LAN hears is what
     * the card says.
     */
    private fun startResponder(port: Int) {
        val options = MdnsResponderOptions(
            peerId = keyPair.peerId,
            port = port,
            address = options.advertiseAddress.ifEmpty { null },
            capabilities = card.capabilities,
            protocols = card.supportedProtocols,
            onPeer = options.onPeer
        )
        mdns = MdnsResponder(options).start()
    }

    /** The number of connections the server currently holds. */
    fun connections(): Int = connections.size

    /** The number of replies the server has sent. */
    fun answered(): Int = dispatcher.answered()

    /**
     * How the server's replay cache is doing: how many envelopes it
     * refused as replays, how many it let through, and how many ids it
     * is holding.
     *
     * The cache is the server's, not a session's — a captured envelope
     * is refused the first time it is replayed, whichever connection it
     * arrives on.
     */
    fun replayStats(): ReplayStats = cache.stats()

    private fun acceptLoop(socket: ServerSocket) {
        while (running.get() && !socket.isClosed) {
            val conn = try {
                socket.accept()
            } catch (e: Exception) {
                // The socket was closed — that is how the server
                // stops, not a failure worth reporting.
                if (running.get() && !socket.isClosed) options.onError?.invoke(e)
                return
            }
            connections.add(conn)
            val worker = Thread {
                try {
                    serveConn(conn)
                } finally {
                    // The worker list is pruned, so a long-running
                    // server does not keep every thread it ever
                    // started.
                    workers.remove(Thread.currentThread())
                }
            }
            worker.isDaemon = true
            worker.name = "netmesh-conn"
            workers.add(worker)
            worker.start()
        }
    }

    /**
     * Runs the responder half of a session: the handshake, and then
     * the dispatcher until the peer goes away.
     */
    private fun serveConn(conn: Socket) {
        try {
            val session = acceptSession(
                conn.getInputStream(),
                conn.getOutputStream(),
                keyPair,
                SessionOpts(
                    card = card,
                    allowPlaintext = false,
                    expectedPeer = options.expectedPeer,
                    // The server's cache, not a private one: the replay
                    // has to be caught whichever connection it arrives
                    // on.
                    cache = cache
                ),
                conn
            )
            // What the peer offers, so the capability gate can ask. The
            // capabilities come from the peer's signed card, which the
            // handshake verified.
            session.card?.let { peerCard ->
                gate.recordCapabilities(peerCard.agentId, peerCard.capabilities)
            }
            dispatcher.serve(session)
        } catch (e: Exception) {
            options.onError?.invoke(e)
        } finally {
            connections.remove(conn)
            runCatching { conn.close() }
        }
    }

    override fun close() {
        running.set(false)
        // The responder says goodbye on the way out, so the service
        // disappears from every peer cache at once instead of
        // lingering for the length of its TTL.
        mdns?.close()
        mdns = null
        listener?.close()
        listener = null
        // The connections are blocked on a read: closing the socket is
        // what tells them the peer is gone.
        synchronized(connections) {
            for (conn in connections) runCatching { conn.close() }
            connections.clear()
        }
    }
}

/**
 * The dispatcher turns the envelopes of a session into calls of the
 * handler and the replies back.
 *
 * Three rules shape it:
 *
 *   - A request is answered exactly once. Either a result or an
 *     error, never both, never neither.
 *   - A reply carries the request's id, so a peer can tell which of
 *     its requests the answer belongs to.
 *   - The handler runs on its own thread, so a handler that blocks
 *     does not block the session it arrived on.
 */
class Dispatcher(private val server: Server) {

    /**
     * The replies the dispatcher has sent.
     *
     * It is incremented after the reply is on the wire, so a caller
     * that waits for it knows the peer has the answer — not merely
     * that the handler has finished.
     */
    private val replyCount = AtomicInteger(0)

    /** The number of replies the dispatcher has sent. */
    fun answered(): Int = replyCount.get()

    /**
     * Reads the envelopes of a session and answers the requests that
     * arrive on it.
     *
     * It returns when the session ends: the peer closed it, the
     * connection broke, or the server was closed.
     */
    fun serve(session: SecureSession) {
        while (true) {
            val env = try {
                session.recv()
            } catch (e: Exception) {
                return
            }
            if (env.type != MessageType.SKILL_REQUEST) {
                // Nothing else on this session is ours to answer.
                continue
            }
            handleRequest(session, env)
        }
    }

    /**
     * Answers one SKILL_REQUEST.
     *
     * The handler runs on its own thread: a handler that blocks does
     * not block the session, and it does not block the other requests
     * that arrive on it.
     */
    fun handleRequest(session: SecureSession, env: Envelope) {
        val body = env.payload.objectValue
        if (body == null) {
            // A request we cannot read is still a request, and it is
            // still answered — with an error, never with silence.
            reply(session, env.from, "", null, "mesh: the request could not be read: the payload is not an object")
            return
        }
        val request = SkillRequestPayload.fromMap(body)

        // The request is admitted or refused before the handler sees
        // it: a refused request never reaches the handler, and the
        // refusal is an answer — never silence.
        val problem = admit(env, env.from, request.skillId)
        if (problem != null) {
            reply(session, env.from, request.requestId, null, problem)
            return
        }

        val worker = Thread {
            val call = Request(
                peer = env.from,
                skill = request.skillId,
                params = request.params,
                requestId = request.requestId,
                sessionId = session.sessionId,
                deadline = if (request.deadline == Instant.EPOCH) null else request.deadline
            )
            var result: Json.Obj? = null
            var error = ""
            try {
                result = invoke(call)
            } catch (e: Exception) {
                error = e.message ?: e.toString()
            }
            reply(session, env.from, request.requestId, result, error)
        }
        worker.isDaemon = true
        worker.name = "netmesh-skill"
        worker.start()
    }

    /**
     * Decides whether a request is answered.
     *
     * Four rules, in this order:
     *
     *   - The address. An envelope addressed to somebody else is not
     *     this server's to answer. The session has already checked who
     *     it came from; this checks where it was sent.
     *   - The gate. A gated envelope type is only for peers that hold
     *     a capability (SPEC §11.5). The gate is disabled by default,
     *     and then it refuses nobody.
     *   - The card is the ceiling. A server answers the skills it
     *     advertises; a skill it did not advertise is refused. A card
     *     that advertises nothing has promised nothing, so there is no
     *     ceiling to enforce.
     *   - The policy is the floor. The author's hook can refuse any
     *     call, but it cannot widen what the card allows.
     *
     * A refusal is an answer: the peer is told why, and the connection
     * stays good — a request that was refused is not a broken request.
     */
    fun admit(env: Envelope, peer: String, skill: String): String? {
        if (!addressedToUs(env.to, server.keyPair.peerId)) {
            return "mesh: the envelope is addressed to ${env.to}, not to this server"
        }
        if (!server.gate.allow(peer, env.type)) {
            return "mesh: $peer holds no capability for ${env.type}: $ERR_NO_CAPABILITY"
        }
        val ceiling = skillNotOffered(server.card, skill, "this server")
        if (ceiling != null) return ceiling
        val authorize = server.options.authorize ?: return null
        val reason = authorize(peer, skill)
        if (reason != null) return "mesh: $peer is not allowed to call \"$skill\": $reason"
        return null
    }

    /**
     * Calls the user's handler.
     *
     * A server with no handler still serves: a request that arrives
     * with no handler is answered with an error, never with silence.
     */
    fun invoke(request: Request): Json.Obj {
        val handler = server.handler
            ?: throw MeshException("mesh: this server has no handler")
        return handler.handle(request)
    }

    /**
     * Sends the one answer to a request.
     *
     * The reply carries the request's id, and the peer matches it to
     * the call it is waiting for.
     */
    fun reply(
        session: SecureSession,
        to: String,
        requestId: String,
        result: Json.Obj?,
        error: String
    ) {
        val payload = SkillResponsePayload(requestId, result, error, Instant.now()).toMap()
        val env = Envelope(
            type = MessageType.SKILL_RESPONSE,
            version = PROTOCOL_VERSION,
            from = server.keyPair.peerId,
            to = to,
            sessionId = session.sessionId,
            id = newId(),
            ts = Instant.now(),
            ttl = 0,
            appProtocol = "",
            appVersion = "",
            payload = payload,
            signature = ""
        )
        try {
            session.send(env)
            // The reply is on the wire now — not merely written to a
            // buffer — so a waiter knows the peer has the answer.
            replyCount.incrementAndGet()
        } catch (e: Exception) {
            server.options.onError?.invoke(e)
        }
    }
}
