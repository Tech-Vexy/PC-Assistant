package netmesh

import java.time.Duration
import java.time.Instant

/**
 * What the admission rules say about one envelope.
 *
 * The wire name is the word the shared vector file pins, so every
 * SDK answers a case with the same word.
 */
enum class Verdict(val wire: String) {
    /** The envelope passed every check. */
    OK("ok"),

    /** The envelope's timestamp is too far in the past. */
    STALE("stale"),

    /** The envelope's timestamp is too far in the future. */
    FUTURE("future"),

    /** The envelope's id has been seen before. */
    REPLAY("replay")
}

/** The freshness window of SPEC §11.2, in seconds. */
const val MAX_CLOCK_SKEW_SECONDS: Long = 300

/** The freshness window of SPEC §11.2. */
val MAX_CLOCK_SKEW: Duration = Duration.ofMinutes(5)

/** The replay cache's capacity. */
const val DEFAULT_MAX_SIZE: Int = 100_000

/** The message a stale envelope is refused with. */
const val ERR_STALE = "admission: stale timestamp"

/** The message a too-new envelope is refused with. */
const val ERR_FUTURE = "admission: future timestamp"

/** The message a replayed envelope is refused with. */
const val ERR_REPLAY = "admission: envelope id is a replay"

/** The message an envelope with no signature is refused with. */
const val ERR_MISSING_SIGNATURE = "admission: missing signature"

/** The message an envelope with a bad signature is refused with. */
const val ERR_INVALID_SIGNATURE = "admission: invalid signature"

/**
 * Thrown when an envelope fails the admission rules.
 *
 * The verdict is on the exception, so a caller can tell a stale
 * envelope from a replay without matching on the message.
 */
class AdmissionException(val verdict: Verdict, message: String) : Exception(message)

/**
 * What the signature rule says about one envelope.
 *
 * It is a separate rule from [Verdict]: SPEC §11.1 (the signature)
 * rather than §11.2 (the freshness window and the dedup).
 */
enum class SignatureVerdict {
    /** The envelope carries a valid signature. */
    OK,

    /** The envelope carries no signature. */
    MISSING,

    /** The signature does not verify. */
    INVALID
}

/**
 * Thrown when an envelope's signature does not verify.
 */
class SignatureException(val verdict: SignatureVerdict, message: String) : Exception(message)

/**
 * The counters an operator watches: how many envelopes the replay
 * cache refused, how many it let through, and how many ids it holds.
 */
data class ReplayStats(val replays: Long, val fresh: Long, val size: Int)

/**
 * Rejects envelope ids that have been seen within the retention
 * window.
 *
 * [checkAndAdd] returns true exactly once per (kind, id) within the
 * window. After the window passes the (kind, id) is forgotten and a
 * later call returns true again — which is what we want, because the
 * entry is no longer "fresh" from a security standpoint.
 *
 * Capacity: when the cache reaches its size, the expired entries are
 * swept first; if it is still full, the oldest entry goes. So the
 * cache cannot grow without bound.
 *
 * Safe to use from several threads.
 */
class ReplayCache(
    private val retention: Duration = MAX_CLOCK_SKEW,
    private val maxSize: Int = DEFAULT_MAX_SIZE
) {
    private val seen = LinkedHashMap<String, Instant>()
    private var hits = 0L
    private var misses = 0L

    /**
     * Records (kind, id) and returns true if it is fresh — that is,
     * if it has not been seen within the retention window.
     *
     * An empty kind or an empty id is refused: an envelope without an
     * id cannot be deduped, and one without a type cannot be reasoned
     * about.
     */
    @Synchronized
    fun checkAndAdd(kind: String, id: String, now: Instant = Instant.now()): Boolean {
        if (kind.isEmpty() || id.isEmpty()) return false
        val key = "$kind|$id"
        val previous = seen[key]
        if (previous != null) {
            if (Duration.between(previous, now) < retention) {
                hits++
                return false
            }
            misses++
            evict(now)
            seen[key] = now
            return true
        }
        misses++
        evict(now)
        seen[key] = now
        return true
    }

    /** Whether (kind, id) is currently remembered. It does not mutate. */
    @Synchronized
    fun has(kind: String, id: String, now: Instant = Instant.now()): Boolean {
        if (kind.isEmpty() || id.isEmpty()) return false
        val previous = seen["$kind|$id"] ?: return false
        return Duration.between(previous, now) < retention
    }

    /** The counters an operator watches. */
    @Synchronized
    fun stats(): ReplayStats = ReplayStats(hits, misses, seen.size)

    /** Clears the cache. */
    @Synchronized
    fun reset() {
        seen.clear()
        hits = 0
        misses = 0
    }

    /** Enforces the size cap: expired entries first, then the oldest. */
    private fun evict(now: Instant) {
        if (seen.size < maxSize) return
        val expired = seen.filterValues { Duration.between(it, now) >= retention }.keys.toList()
        expired.forEach { seen.remove(it) }
        if (seen.size < maxSize) return
        var oldestKey: String? = null
        var oldest: Instant? = null
        for (entry in seen) {
            val ts = entry.value
            if (oldest == null || ts.isBefore(oldest)) {
                oldest = ts
                oldestKey = entry.key
            }
        }
        if (oldestKey != null) seen.remove(oldestKey)
    }
}

/**
 * The SPEC §11.2 admission rules.
 *
 * SPEC §11.2 says:
 *
 *  - Every envelope has a "ts" timestamp and a UUID "id".
 *  - Recipients reject envelopes with "ts" more than 5 minutes in the
 *    past or future.
 *  - Envelopes with the same "id" are deduped.
 *
 * And SPEC §12 says a conformant implementation MUST "Reject
 * envelopes with stale ts".
 *
 * Those two rules were written down in v1.0 and this SDK never
 * checked either of them. So did the other four, and the failure
 * mode is the quiet one: a captured envelope could be replayed at any
 * later time and nothing said so.
 *
 * Two rules, and they cover each other:
 *
 *  - The **freshness** rule catches a replay that is *old*: an
 *    envelope more than five minutes old is refused whatever it is.
 *  - The **replay cache** catches a replay that is *recent*: within
 *    the window, the same "id" is seen twice.
 *
 * This is the same module as the Go's "pkg/admission", the
 * TypeScript's "admission", the Python's "netmesh.admission" and the
 * Rust's "netmesh::admission". The shared vector file
 * "test/admission_vectors.json" pins their answers to the Go's, case
 * for case.
 */
object Admission {
    /**
     * The signature rule, at SPEC §11.1.
     *
     * §11.1 says:
     *
     *  - Every envelope is signed with the sender's ed25519 key.
     *  - Recipients MUST verify the signature.
     *
     * The sender's public key comes out of the envelope's own "from":
     * a peer id *is* the hex of the public key. So the check needs
     * nothing but the envelope itself.
     *
     * HELLO envelopes are exempt: the sender has not yet proved its
     * identity, so there is no known key to check against. A
     * responder accepts the HELLO and uses it to register the peer's
     * public key, and enforces signatures from there on.
     *
     * An envelope whose payload is encrypted is checked like any
     * other: the session signs *after* encrypting, so the signature
     * covers the ciphertext, and that is what the recipient verifies.
     */
    fun checkSignature(env: Envelope): SignatureVerdict {
        if (env.type == MessageType.HELLO) return SignatureVerdict.OK
        if (env.signature.isEmpty()) return SignatureVerdict.MISSING
        val publicKey = env.from.unhex() ?: return SignatureVerdict.INVALID
        return if (verifyEnvelope(env, publicKey)) {
            SignatureVerdict.OK
        } else {
            SignatureVerdict.INVALID
        }
    }

    /** The error a signature verdict turns into. */
    fun signatureError(verdict: SignatureVerdict): SignatureException = when (verdict) {
        SignatureVerdict.MISSING -> SignatureException(verdict, ERR_MISSING_SIGNATURE)
        SignatureVerdict.INVALID -> SignatureException(verdict, ERR_INVALID_SIGNATURE)
        SignatureVerdict.OK -> throw IllegalArgumentException("admission: ok is not a failure")
    }

    /**
     * The freshness rule, at a given moment.
     *
     * The window is symmetric: an envelope from five minutes ahead is
     * refused just as one from five minutes behind is. A clock that
     * runs fast is as suspicious as one that runs slow.
     *
     * The window is inclusive: an envelope exactly [skew] old is
     * still fresh; one millisecond older is not.
     */
    fun checkFreshnessAt(ts: Instant, now: Instant, skew: Duration = MAX_CLOCK_SKEW): Verdict {
        val delta = Duration.between(ts, now)
        if (delta > skew) return Verdict.STALE
        if (delta < skew.negated()) return Verdict.FUTURE
        return Verdict.OK
    }

    /**
     * Applies both rules to one envelope.
     *
     * The freshness rule comes first: a stale envelope is refused
     * whatever else is true of it, and its id is not remembered —
     * there is no point remembering the id of something that was
     * refused.
     *
     * The cache may be null, in which case only the freshness rule
     * applies.
     */
    fun check(env: Envelope, now: Instant = Instant.now(), cache: ReplayCache? = null): Verdict {
        val verdict = checkFreshnessAt(env.ts, now)
        if (verdict != Verdict.OK) return verdict
        if (cache == null) return Verdict.OK
        if (!cache.checkAndAdd(env.type, env.id, now)) return Verdict.REPLAY
        return Verdict.OK
    }

    /** The error an envelope's verdict turns into. */
    fun error(verdict: Verdict): AdmissionException = when (verdict) {
        Verdict.STALE -> AdmissionException(verdict, ERR_STALE)
        Verdict.FUTURE -> AdmissionException(verdict, ERR_FUTURE)
        Verdict.REPLAY -> AdmissionException(verdict, ERR_REPLAY)
        Verdict.OK -> throw IllegalArgumentException("admission: ok is not a failure")
    }
}

// ----- the capability gate (SPEC §11.5) -------------------------------------

/** The message a peer with no capability is refused with. */
const val ERR_NO_CAPABILITY = "admission: the peer holds no capability"

/** The address of everybody. */
const val ADDRESS_BROADCAST = "<broadcast>"

/** The address of a router. */
const val ADDRESS_ROUTER = "<router>"

/**
 * Whether an envelope addressed to [to] is for [selfId].
 *
 * An envelope with no address is accepted: some envelopes on the wire
 * carry no "to", and refusing them would break peers that do not set it.
 * An envelope addressed to somebody else is refused — this mesh is not the
 * one that should answer it.
 *
 * The two wildcards are for everybody: <broadcast> and <router>.
 */
fun addressedToUs(to: String, selfId: String): Boolean =
    to.isEmpty() || to == selfId || to == ADDRESS_BROADCAST || to == ADDRESS_ROUTER

/**
 * Enforces "must hold a capability" on the envelope types an operator has
 * gated.
 *
 * The model:
 *
 *  - A peer holds zero or more capability ids, recorded with
 *    [recordCapabilities] — in the mesh, from the peer's signed card.
 *  - When [requireCapability] has been called for an envelope type, an
 *    envelope of that type from a peer that holds no capability is
 *    refused.
 *
 * The gate is disabled until [enable] is called, so a gate that is wired up
 * but not configured refuses nobody.
 *
 * Safe to use from several threads.
 */
class CapabilityGate {
    private val lock = Object()
    private val peers = LinkedHashMap<String, MutableSet<String>>()
    private val gated = LinkedHashSet<String>()
    private var enabled = false

    /** Starts enforcing the checks. */
    fun enable() {
        synchronized(lock) { enabled = true }
    }

    /** Stops enforcing the checks. The gate is then a no-op. */
    fun disable() {
        synchronized(lock) { enabled = false }
    }

    /** Whether the gate is enforcing the checks. */
    fun isEnabled(): Boolean = synchronized(lock) { enabled }

    /**
     * Marks an envelope type as gated.
     *
     * A peer that sends an envelope of this type has to hold at least one
     * recorded capability.
     */
    fun requireCapability(envType: String) {
        synchronized(lock) { gated.add(envType) }
    }

    /** Whether an envelope type is gated. */
    fun isGated(envType: String): Boolean = synchronized(lock) { gated.contains(envType) }

    /**
     * Associates capability ids with a peer.
     *
     * In the mesh the ids come from the peer's signed card, so they are as
     * trustworthy as the card itself.
     */
    fun recordCapabilities(peer: String, capIds: List<String>) {
        synchronized(lock) {
            val caps = peers.getOrPut(peer) { LinkedHashSet() }
            caps.addAll(capIds)
        }
    }

    /** Removes every capability recorded for a peer. */
    fun revokeCapabilities(peer: String) {
        synchronized(lock) { peers.remove(peer) }
    }

    /**
     * Whether the peer may send an envelope of this type.
     *
     * The gate is disabled -> allow. The type is not gated -> allow.
     * Otherwise the peer has to hold at least one capability.
     */
    fun allow(peer: String, envType: String): Boolean = synchronized(lock) {
        if (!enabled) return@synchronized true
        if (!gated.contains(envType)) return@synchronized true
        val caps = peers[peer]
        caps != null && caps.isNotEmpty()
    }

    /** Whether the peer holds a specific capability id. */
    fun hasCapability(peer: String, capId: String): Boolean = synchronized(lock) {
        peers[peer]?.contains(capId) == true
    }

    /** How many peers have recorded capabilities. It is for monitoring. */
    fun peerCount(): Int = synchronized(lock) { peers.size }
}