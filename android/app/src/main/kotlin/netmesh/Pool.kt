package netmesh

import java.io.Closeable
import java.net.InetSocketAddress
import java.net.Socket
import java.time.Duration
import java.time.Instant

/**
 * The defaults the pool contract names.
 */
object PoolDefaults {

    /**
     * How many connections the pool holds for one peer by default.
     *
     * Four is enough for an agent that fans work out to a peer, and
     * small enough that a mesh does not hold a pile of sockets open.
     */
    const val MAX_CONNS_PER_PEER = 4

    /**
     * How long a connection that nobody is using is kept, in seconds.
     *
     * A connection is worth keeping: the handshake is the expensive
     * part, and a peer that is gone is noticed when the socket closes.
     * But a mesh must not hold sockets open for ever, so an idle
     * connection goes away.
     */
    const val IDLE_TIMEOUT_SECONDS = 60L
}

/**
 * One pooled connection: the session on it, and when it was last used.
 */
internal class PooledConn(
    /** The peer this connection talks to. */
    val peer: String,
    /** The session on the connection. */
    val session: SecureSession,
    /** The socket underneath it, so the connection can be closed. */
    val socket: Closeable?,
    /** When the connection last carried an exchange. */
    var lastUsed: Instant,
    /**
     * Whether the pool keeps this connection.
     *
     * A mesh with the pool off opens a connection for every call and
     * closes it afterwards, the way it did before v1.21.
     */
    val pooled: Boolean
)

/**
 * The pool of one peer.
 */
private class PeerPool {
    /** The connections that are ready to be used. */
    val idle = ArrayList<PooledConn>()

    /**
     * How many connections the pool holds for this peer: the idle
     * ones and the ones a call is using.
     */
    var live = 0
}

/**
 * The pool holds the connections to the peers.
 *
 * A call takes a connection out of the pool and puts it back when it
 * is done. Two things follow from that:
 *
 *   - Several calls to the same peer can be in flight at once, each
 *     on its own connection, so a slow peer does not serialise the
 *     calls made to it.
 *   - A connection that just carried an exchange is reused by the
 *     next call, so a peer that answers ten calls in a row sees one
 *     handshake, not ten.
 *
 * The pool holds at most `maxConnsPerPeer` connections for one peer. A
 * call that finds the pool at its cap waits for a connection to come
 * free, up to its deadline.
 */
internal class ConnectionPool(private val mesh: Mesh) {

    private val lock = Object()
    private val peers = LinkedHashMap<String, PeerPool>()
    private val all = LinkedHashSet<PooledConn>()
    private var closed = false
    private var janitorRunning = false

    /**
     * Takes a connection to the peer.
     *
     * An idle connection is handed straight back. If there is none and
     * the pool is below its cap, a new connection is opened. If the
     * pool is at its cap, the call waits for a connection to come
     * free, up to the deadline.
     */
    fun acquire(peer: String, deadline: Instant): PooledConn {
        if (mesh.options.disablePool) {
            // No pool: a fresh connection for every call.
            return dial(peer)
        }
        while (true) {
            var toDial = false
            synchronized(lock) {
                if (closed) throw MeshException("mesh: the mesh is closed")
                val pp = peerPoolLocked(peer)
                if (pp.idle.isNotEmpty()) {
                    return pp.idle.removeAt(pp.idle.size - 1)
                }
                if (pp.live < max()) {
                    pp.live++
                    toDial = true
                } else {
                    // The pool is at its cap: wait for a connection to
                    // come free, or for the deadline.
                    val left = Duration.between(Instant.now(), deadline)
                    if (left.isZero || left.isNegative) {
                        throw MeshException("mesh: no connection to $peer before the deadline")
                    }
                    lock.wait(left.toMillis(), (left.toNanos() % 1_000_000L).toInt())
                }
            }
            if (toDial) {
                // The handshake is slow, so it happens outside the
                // lock: one slow peer must not hold up the others.
                return try {
                    val conn = dial(peer)
                    synchronized(lock) { all.add(conn) }
                    conn
                } catch (e: Exception) {
                    synchronized(lock) { peerPoolLocked(peer).live-- }
                    nudgeLocked()
                    throw e
                }
            }
        }
    }

    /**
     * Puts a connection back into the pool.
     *
     * A healthy connection goes back to the idle list, and the next
     * call to that peer reuses it. A broken one is closed: a
     * connection that failed once may fail again, and a stale
     * connection is worse than a new one.
     */
    fun release(conn: PooledConn, healthy: Boolean) {
        var toClose: Closeable? = null
        synchronized(lock) {
            val pp = peerPoolLocked(conn.peer)
            if (closed || !healthy || !conn.pooled) {
                if (conn.pooled) pp.live--
                all.remove(conn)
                toClose = conn.socket
            } else {
                conn.lastUsed = Instant.now()
                pp.idle.add(conn)
                startJanitorLocked()
            }
            nudgeLocked()
        }
        toClose?.let { runCatching { it.close() } }
    }

    /**
     * Opens a connection to the peer and runs the handshake.
     *
     * The handshake is the expensive part of a call: X25519, HKDF and
     * the peer's signed card, which is verified as it arrives. A
     * connection that has been through it can be used again without it.
     */
    fun dial(peer: String): PooledConn {
        val address = mesh.addressOf(peer)
            ?: throw MeshException("mesh: there is no address for $peer")

        val host = address.substringBeforeLast(':')
        val port = address.substringAfterLast(':').toIntOrNull()
            ?: throw MeshException("mesh: the address for $peer is not host:port")
        val socket = Socket()
        try {
            socket.connect(InetSocketAddress(host, port), mesh.options.deadline.toMillis().toInt())
            socket.soTimeout = mesh.options.deadline.toMillis().toInt()
        } catch (e: Exception) {
            runCatching { socket.close() }
            // The address was stale: drop it, the table has one entry
            // per peer and a stale entry is worse than none.
            mesh.forget(peer)
            throw MeshException("mesh: dial $address: ${e.message}")
        }

        val session = try {
            dialSession(
                socket.getInputStream(),
                socket.getOutputStream(),
                mesh.keyPair,
                peer,
                SessionOpts(
                    card = mesh.card,
                    allowPlaintext = false,
                    // The peer we asked for is the peer we will talk
                    // to: a relay that answers in its own name is
                    // refused.
                    expectedPeer = mesh.options.expectedPeer.ifEmpty { peer },
                    // The mesh's cache, not a private one: a replay has
                    // to be caught whichever connection it arrives on.
                    cache = mesh.cache
                ),
                socket
            )
        } catch (e: Exception) {
            runCatching { socket.close() }
            throw e
        }

        // The peer's card arrived with the handshake, so the client
        // knows what the peer offers before it asks for anything.
        mesh.remember(peer, address, session.card)

        return PooledConn(peer, session, socket, Instant.now(), !mesh.options.disablePool)
    }

    /**
     * Registers a connection that was opened outside an [acquire].
     *
     * The slot in the pool's count is taken here, because the
     * connection was not counted when it was reserved.
     */
    fun adopt(conn: PooledConn) {
        synchronized(lock) {
            all.add(conn)
            if (conn.pooled) peerPoolLocked(conn.peer).live++
        }
    }

    /**
     * Closes the connections that have been idle for too long.
     *
     * The pool keeps a connection because the handshake is worth
     * keeping. It does not keep it for ever: an agent that has gone
     * away is noticed when its socket closes, and a mesh that never
     * closes its sockets is a mesh that leaks them.
     *
     * It returns how many idle connections are left.
     */
    fun sweep(now: Instant): Int {
        val timeout = idleTimeout()
        if (timeout.isZero || timeout.isNegative) return 0
        val stale = ArrayList<PooledConn>()
        var left = 0
        synchronized(lock) {
            for (pp in peers.values) {
                val kept = ArrayList<PooledConn>()
                for (c in pp.idle) {
                    if (Duration.between(c.lastUsed, now) > timeout) {
                        stale.add(c)
                        pp.live--
                        all.remove(c)
                    } else {
                        kept.add(c)
                    }
                }
                pp.idle.clear()
                pp.idle.addAll(kept)
                left += pp.idle.size
            }
            nudgeLocked()
        }
        for (c in stale) runCatching { c.socket?.close() }
        return left
    }

    /**
     * Closes every connection the pool holds, idle and busy.
     *
     * A call that is using a connection sees the socket close under it
     * and fails. That is what should happen: the mesh is going away.
     */
    fun close() {
        val allConns: List<PooledConn>
        synchronized(lock) {
            if (closed) return
            closed = true
            allConns = ArrayList(all)
            all.clear()
            peers.clear()
            nudgeLocked()
        }
        for (c in allConns) runCatching { c.socket?.close() }
    }

    /**
     * How many connections the pool holds for a peer: the idle ones and
     * the ones a call is using.
     *
     * It is for the tests and for the status of a mesh.
     */
    fun count(peer: String): Int = synchronized(lock) { peers[peer]?.live ?: 0 }

    /** How many connections the pool holds for every peer together. */
    fun total(): Int = synchronized(lock) { all.size }

    // ---- the janitor ------------------------------------------------------

    /**
     * Starts the janitor if it is not already running.
     *
     * The janitor closes the connections that have been idle for too
     * long. It runs only while the pool holds an idle connection: a
     * mesh that is not calling anybody has nothing to sweep, and a
     * phone should not wake up every second for a connection it is not
     * using.
     */
    private fun startJanitorLocked() {
        if (janitorRunning || closed) return
        janitorRunning = true
        val thread = Thread {
            while (true) {
                try {
                    Thread.sleep(1000)
                } catch (e: InterruptedException) {
                    return@Thread
                }
                val left = sweep(Instant.now())
                synchronized(lock) {
                    if (closed || left == 0) {
                        janitorRunning = false
                        return@Thread
                    }
                }
            }
        }
        thread.isDaemon = true
        thread.name = "netmesh-janitor"
        thread.start()
    }

    // ---- the helpers ------------------------------------------------------

    /**
     * The pool of a peer, making one if it is the first time.
     *
     * The caller holds the lock.
     */
    private fun peerPoolLocked(peer: String): PeerPool {
        var pp = peers[peer]
        if (pp == null) {
            pp = PeerPool()
            peers[peer] = pp
        }
        return pp
    }

    /**
     * Wakes the waiters: something about the pool changed.
     *
     * The caller holds the lock.
     */
    private fun nudgeLocked() {
        lock.notifyAll()
    }

    /** How many connections the pool holds for one peer. */
    private fun max(): Int {
        val n = mesh.options.maxConnsPerPeer
        return if (n <= 0) PoolDefaults.MAX_CONNS_PER_PEER else n
    }

    /** How long an unused connection is kept. */
    private fun idleTimeout(): Duration {
        val t = mesh.options.idleTimeout
        return if (t.isZero || t.isNegative) {
            Duration.ofSeconds(PoolDefaults.IDLE_TIMEOUT_SECONDS)
        } else {
            t
        }
    }
}
