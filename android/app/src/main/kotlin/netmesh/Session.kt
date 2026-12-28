package netmesh

import java.io.Closeable
import java.io.InputStream
import java.io.OutputStream
import java.security.SecureRandom
import java.time.Instant

/** The AEAD identifier that appears in an encrypted payload. */
const val AEAD_ALG = "xchacha20-poly1305"

/**
 * The additional authenticated data for an envelope.
 *
 * It binds the ciphertext to the envelope's header, so a relay
 * cannot move an encrypted payload into a different envelope: the
 * tag would no longer check out.
 */
fun aadHeader(type: String, from: String, to: String, id: String): ByteArray =
    "$type\n$from\n$to\n$id".toByteArray(Charsets.UTF_8)

/**
 * An encrypted envelope channel between two agents.
 *
 * The header stays in the clear — a relay has to route it — and the
 * payload is sealed with XChaCha20-Poly1305 under a key that came
 * from an ephemeral X25519 exchange, so the relay sees ciphertext
 * and cannot decrypt a recorded session later.
 */
class SecureSession internal constructor(
    private val reader: FrameReader,
    private val writer: FrameWriter,
    private val keyPair: KeyPair,
    private val key: ByteArray?,
    /** The remote agent's peer id. */
    val peer: String,
    /** The remote agent's card, from the handshake. */
    val card: AgentCard?,
    /** The handshake's session identifier. */
    val sessionId: String,
    private val stream: Closeable?,
    /**
     * The replay cache: the envelope ids this session has already seen
     * (SPEC §11.2).
     *
     * It is the caller's cache when the caller gave one, and a private
     * one otherwise.
     */
    private val cache: ReplayCache = ReplayCache()
) : Closeable {

    /** Whether the session encrypts its payloads. */
    val encrypted: Boolean get() = key != null

    /**
     * This agent's own peer id.
     *
     * The session knows who it is talking to — [peer] — and who it
     * is, which is what an envelope's "from" field has to carry.
     */
    val self: String get() = keyPair.peerId

    /** The session key, or null for a plaintext session. */
    fun sessionKey(): ByteArray? = key?.copyOf()

    /**
     * The write lock.
     *
     * Two writers on one session would interleave their frames, so
     * the writes are serialised. The dispatcher may have several
     * handlers finishing at the same moment.
     */
    private val writeLock = Any()

    /** Writes an envelope, encrypting its payload. */
    fun send(env: Envelope): Envelope {
        val sealed = if (key != null) encryptPayload(env, key) else env
        synchronized(writeLock) {
            return writer.write(sealed, keyPair)
        }
    }

    /**
     * Reads an envelope and decrypts its payload.
     *
     * A plaintext envelope on an encrypted session is an error: it
     * would mean the peer fell back to the clear.
     *
     * The envelope has to pass the SPEC §11 rules before it is handed
     * over: its signature has to be the peer's (§11.1), its timestamp
     * has to be inside the five-minute window, and its id has to be one
     * this session has not seen before (§11.2). An envelope that fails
     * any of them is an error, not a silent drop.
     */
    fun recv(): Envelope {
        val env = reader.read()
        if (peer.isNotEmpty() && env.from.isNotEmpty() && env.from != peer) {
            throw ProtocolException("secure: envelope from \"${env.from}\", session peer is \"$peer\"")
        }
        // SPEC §11.1: the envelope has to be signed by the peer, and
        // the check comes before the decrypt because the signature
        // covers the ciphertext — the session signs after encrypting.
        val signature = Admission.checkSignature(env)
        if (signature != SignatureVerdict.OK) throw Admission.signatureError(signature)
        val received = if (key == null) {
            env
        } else {
            if (!isEncrypted(env)) {
                throw ProtocolException("secure: expected an encrypted payload, got \"${env.type}\"")
            }
            decryptPayload(env, key)
        }
        // SPEC §11.2: a fresh timestamp, and an id this session has
        // not already seen. The two rules cover each other — the
        // freshness rule catches the old replay, the cache catches
        // the recent one.
        val verdict = Admission.check(received, Instant.now(), cache)
        if (verdict != Verdict.OK) throw Admission.error(verdict)
        return received
    }

    /**
     * How the replay cache is doing: how many envelopes it refused as
     * replays, how many it let through, and how many ids it holds.
     */
    fun replayStats(): ReplayStats = cache.stats()

    override fun close() {
        stream?.close()
    }
}

/** Whether the envelope's payload is an encrypted one. */
fun isEncrypted(env: Envelope): Boolean {
    val payload = env.payload.objectValue ?: return false
    return payload.str("alg") == AEAD_ALG
}

/**
 * The encrypted payload's wire form.
 *
 * It is a JSON object: the algorithm, the base64 nonce and the
 * base64 ciphertext.
 */
fun encryptedPayloadJson(nonce: ByteArray, ciphertext: ByteArray): Json.Obj = Json.obj(
    "alg" to Json.str(AEAD_ALG),
    "nonce" to Json.str(nonce.base64()),
    "ct" to Json.str(ciphertext.base64())
)

/**
 * Replaces the envelope's payload with its encrypted form.
 *
 * The payload is a JSON value on the wire, so it is sealed as its
 * JSON bytes.
 */
fun encryptPayload(env: Envelope, key: ByteArray, nonce: ByteArray? = null): Envelope =
    encryptPayloadBytes(env, JsonWriter.bytes(env.payload), key, nonce)

/**
 * Replaces the envelope's payload with the encrypted form of the
 * given bytes.
 *
 * The payload on the wire is a JSON value, but what it *carries* is
 * the encrypted bytes — so the sealing is over the raw bytes.
 */
fun encryptPayloadBytes(
    env: Envelope,
    plaintext: ByteArray,
    key: ByteArray,
    nonce: ByteArray? = null
): Envelope {
    val aad = aadHeader(env.type, env.from, env.to, env.id)
    val theNonce = nonce ?: ByteArray(24).also { SecureRandom().nextBytes(it) }
    val ciphertext = XChaCha20Poly1305.seal(key, theNonce, plaintext, aad)
    return env.copy(payload = encryptedPayloadJson(theNonce, ciphertext))
}

/** Decrypts the envelope's payload in place. */
fun decryptPayload(env: Envelope, key: ByteArray): Envelope {
    val payload = env.payload.objectValue
        ?: throw ProtocolException("secure: the payload is not an encrypted one")
    val nonce = payload.str("nonce")?.unbase64()
        ?: throw ProtocolException("secure: the payload has no nonce")
    val ciphertext = payload.str("ct")?.unbase64()
        ?: throw ProtocolException("secure: the payload has no ciphertext")
    val aad = aadHeader(env.type, env.from, env.to, env.id)
    val plaintext = try {
        XChaCha20Poly1305.open(key, nonce, ciphertext, aad)
    } catch (e: Exception) {
        throw ProtocolException("secure: decrypt: ${e.message}")
    }
    return env.copy(payload = JsonParser.parse(plaintext))
}

/** The options for a session. */
class SessionOpts(
    /** The local agent's card. The handshake exchanges cards. */
    var card: AgentCard? = null,
    /**
     * Permits a session with no session key, for a peer that does
     * not support the key exchange.
     *
     * Without it, a peer that does not answer with an ephemeral key
     * is an error rather than a silent downgrade to plaintext.
     */
    var allowPlaintext: Boolean = false,
    /**
     * Pins the remote peer.
     *
     * The responder learns the peer's identity from the signed
     * HELLO, so it knows *who* is talking — but not whether it is
     * who the operator wanted. Setting this rejects any other peer.
     */
    var expectedPeer: String = "",
    /**
     * The replay cache: the envelope ids already seen (SPEC §11.2).
     *
     * Leave it null and the session makes its own. That is right for a
     * session that stands alone.
     *
     * A mesh passes its own: the mesh holds several connections to the
     * same peer — four by default — and a per-session cache would let a
     * captured envelope be replayed once per connection. One cache per
     * mesh catches the replay the first time.
     */
    var cache: ReplayCache? = null
)

/**
 * Runs the initiator side of an encrypted session.
 *
 * The handshake is in the clear — the cards and the ephemeral keys
 * are public — and the session key is derived from the WELCOME's
 * ephemeral key.
 */
fun dialSession(
    input: InputStream,
    output: OutputStream,
    self: KeyPair,
    peer: String,
    opts: SessionOpts,
    closeable: Closeable? = null
): SecureSession {
    val card = opts.card ?: throw IllegalArgumentException("secure: no agent card")
    val reader = FrameReader(input)
    val writer = FrameWriter(output)

    // The ephemeral keypair for the session key.
    val (ephemeralPrivate, ephemeralPublic) = x25519Generate()
    val nonce = newNonce()

    val hello = HelloPayload(card, HelloCapabilities(), nonce, ephemeralPublic.base64()).toMap()
    val env = Envelope(
        type = MessageType.HELLO,
        version = PROTOCOL_VERSION,
        from = self.peerId,
        to = peer,
        sessionId = "",
        id = newId(),
        ts = Instant.now(),
        ttl = 0,
        appProtocol = "",
        appVersion = "",
        payload = hello,
        signature = ""
    )
    writer.write(env, self)

    // The WELCOME.
    val welcomeEnv = reader.read()
    if (welcomeEnv.type != MessageType.WELCOME) {
        throw ProtocolException("handshake: expected WELCOME, got \"${welcomeEnv.type}\"")
    }
    // The WELCOME carries the responder's ephemeral key, so it has
    // to be authentic: without this check a relay could strip the
    // ephemeral and force the session back to plaintext.
    verifyPeerEnvelope(welcomeEnv)
    if (opts.expectedPeer.isNotEmpty() && welcomeEnv.from != opts.expectedPeer) {
        throw ProtocolException(
            "handshake: WELCOME from \"${welcomeEnv.from}\", expected peer \"${opts.expectedPeer}\""
        )
    }
    val welcome = WelcomePayload.fromMap(welcomeEnv.payload.objectValue ?: Json.Obj(linkedMapOf()))
    if (welcome.status != "accepted") {
        throw ProtocolException("handshake: rejected: ${welcome.reason}")
    }
    if (welcome.peerNonce != nonce) {
        throw ProtocolException("handshake: nonce mismatch in WELCOME")
    }
    val remoteCard = welcome.card ?: throw ProtocolException("handshake: WELCOME missing card")
    val cardProblem = remoteCard.verify()
    if (cardProblem != null) throw ProtocolException("handshake: card verify: $cardProblem")
    if (opts.expectedPeer.isNotEmpty() && remoteCard.agentId != opts.expectedPeer) {
        throw ProtocolException(
            "handshake: WELCOME card is for \"${remoteCard.agentId}\", expected peer \"${opts.expectedPeer}\""
        )
    }

    // The key exchange.
    var key: ByteArray? = null
    if (welcome.ephemeral.isNotEmpty()) {
        val remoteEphemeral = welcome.ephemeral.unbase64()
            ?: throw ProtocolException("handshake: bad ephemeral key")
        val shared = x25519SharedSecret(ephemeralPrivate, remoteEphemeral)
        val remoteStatic = remoteCard.publicKey.unhex()
            ?: throw ProtocolException("handshake: bad peer id")
        key = SessionKeys.derive(self.publicKey, remoteStatic, shared)
    } else if (!opts.allowPlaintext) {
        throw ProtocolException("secure: the peer did not agree to a session key")
    }

    // The CHALLENGE.
    val challenge = ByteArray(32).also { SecureRandom().nextBytes(it) }
    val challengePayload = ChallengePayload(challenge.hex(), Instant.now()).toMap()
    val challengeEnv = Envelope(
        type = MessageType.CHALLENGE,
        version = PROTOCOL_VERSION,
        from = self.peerId,
        to = remoteCard.agentId,
        sessionId = "",
        id = newId(),
        ts = Instant.now(),
        ttl = 0,
        appProtocol = "",
        appVersion = "",
        payload = challengePayload,
        signature = ""
    )
    writer.write(challengeEnv, self)

    // The RESPONSE.
    val responseEnv = reader.read()
    if (responseEnv.type != MessageType.RESPONSE) {
        throw ProtocolException("handshake: expected RESPONSE, got \"${responseEnv.type}\"")
    }
    val response = ResponsePayload.fromMap(responseEnv.payload.objectValue ?: Json.Obj(linkedMapOf()))
    val expected = sha256((remoteCard.agentId + challenge.hex()).toByteArray(Charsets.UTF_8)).hex()
    if (response.digest != expected) {
        throw ProtocolException("handshake: response digest mismatch")
    }

    // The READY.
    val sessionId = newSessionId()
    val readyPayload = ReadyPayload(sessionId, card.endpoints).toMap()
    val readyEnv = Envelope(
        type = MessageType.READY,
        version = PROTOCOL_VERSION,
        from = self.peerId,
        to = remoteCard.agentId,
        sessionId = "",
        id = newId(),
        ts = Instant.now(),
        ttl = 0,
        appProtocol = "",
        appVersion = "",
        payload = readyPayload,
        signature = ""
    )
    writer.write(readyEnv, self)

    // The READY_ACK.
    val ackEnv = reader.read()
    if (ackEnv.type != MessageType.READY_ACK) {
        throw ProtocolException("handshake: expected READY_ACK, got \"${ackEnv.type}\"")
    }
    val ack = ReadyAckPayload.fromMap(ackEnv.payload.objectValue ?: Json.Obj(linkedMapOf()))
    if (ack.sessionId != sessionId) {
        throw ProtocolException("handshake: session id mismatch")
    }

    return SecureSession(reader, writer, self, key, remoteCard.agentId, remoteCard, sessionId, closeable, opts.cache ?: ReplayCache())
}

/**
 * Runs the responder side of an encrypted session.
 *
 * It waits for the initiator's HELLO, answers with its own ephemeral
 * key when the initiator asked for one, and derives the shared
 * session key.
 */
fun acceptSession(
    input: InputStream,
    output: OutputStream,
    self: KeyPair,
    opts: SessionOpts,
    closeable: Closeable? = null
): SecureSession {
    val card = opts.card ?: throw IllegalArgumentException("secure: no agent card")
    val reader = FrameReader(input)
    val writer = FrameWriter(output)

    val helloEnv = reader.read()
    if (helloEnv.type != MessageType.HELLO) {
        throw ProtocolException("handshake: expected HELLO, got \"${helloEnv.type}\"")
    }
    val hello = HelloPayload.fromMap(helloEnv.payload.objectValue ?: Json.Obj(linkedMapOf()))
    val remoteCard = hello.card ?: throw ProtocolException("handshake: HELLO missing card")
    val peer = helloEnv.from

    val cardProblem = remoteCard.verify()
    if (cardProblem != null) {
        sendRejected(writer, self, card, peer, "bad_card", cardProblem)
        throw ProtocolException("handshake: peer card: $cardProblem")
    }
    verifyPeerEnvelope(helloEnv)
    if (helloEnv.to.isNotEmpty() && helloEnv.to != self.peerId) {
        sendRejected(writer, self, card, peer, "bad_addressee", "HELLO addressed to \"${helloEnv.to}\"")
        throw ProtocolException("handshake: HELLO addressed to \"${helloEnv.to}\", expected \"${self.peerId}\"")
    }
    if (opts.expectedPeer.isNotEmpty() && helloEnv.from != opts.expectedPeer) {
        sendRejected(writer, self, card, peer, "unexpected_peer", "HELLO from \"${helloEnv.from}\"")
        throw ProtocolException("handshake: HELLO from \"${helloEnv.from}\", expected peer \"${opts.expectedPeer}\"")
    }

    // The responder's half of the key exchange. Participation is
    // mutual: encryption that one side can force on the other is not
    // encryption.
    var ephemeralPrivate: ByteArray? = null
    var ephemeralPublic = ""
    if (hello.ephemeral.isNotEmpty()) {
        val pair = x25519Generate()
        ephemeralPrivate = pair.first
        ephemeralPublic = pair.second.base64()
    }

    val myNonce = newNonce()
    val welcomePayload = WelcomePayload(
        card = card,
        capabilities = HelloCapabilities(),
        status = "accepted",
        reason = "",
        peerNonce = hello.nonce,
        nonce = myNonce,
        ephemeral = ephemeralPublic
    ).toMap()
    val welcomeEnv = Envelope(
        type = MessageType.WELCOME,
        version = PROTOCOL_VERSION,
        from = self.peerId,
        to = remoteCard.agentId,
        sessionId = "",
        id = newId(),
        ts = Instant.now(),
        ttl = 0,
        appProtocol = "",
        appVersion = "",
        payload = welcomePayload,
        signature = ""
    )
    writer.write(welcomeEnv, self)

    var key: ByteArray? = null
    if (ephemeralPrivate != null) {
        val remoteEphemeral = hello.ephemeral.unbase64()
            ?: throw ProtocolException("handshake: bad ephemeral key")
        val shared = x25519SharedSecret(ephemeralPrivate, remoteEphemeral)
        val remoteStatic = remoteCard.publicKey.unhex()
            ?: throw ProtocolException("handshake: bad peer id")
        key = SessionKeys.derive(self.publicKey, remoteStatic, shared)
    }

    // The CHALLENGE.
    val challengeEnv = reader.read()
    if (challengeEnv.type != MessageType.CHALLENGE) {
        throw ProtocolException("handshake: expected CHALLENGE, got \"${challengeEnv.type}\"")
    }
    val challenge = ChallengePayload.fromMap(challengeEnv.payload.objectValue ?: Json.Obj(linkedMapOf()))

    // The RESPONSE.
    val digest = sha256((self.peerId + challenge.payload).toByteArray(Charsets.UTF_8)).hex()
    val responsePayload = ResponsePayload(digest).toMap()
    val responseEnv = Envelope(
        type = MessageType.RESPONSE,
        version = PROTOCOL_VERSION,
        from = self.peerId,
        to = remoteCard.agentId,
        sessionId = "",
        id = newId(),
        ts = Instant.now(),
        ttl = 0,
        appProtocol = "",
        appVersion = "",
        payload = responsePayload,
        signature = ""
    )
    writer.write(responseEnv, self)

    // The READY.
    val readyEnv = reader.read()
    if (readyEnv.type != MessageType.READY) {
        throw ProtocolException("handshake: expected READY, got \"${readyEnv.type}\"")
    }
    val ready = ReadyPayload.fromMap(readyEnv.payload.objectValue ?: Json.Obj(linkedMapOf()))

    // The READY_ACK.
    val ackPayload = ReadyAckPayload(ready.sessionId).toMap()
    val ackEnv = Envelope(
        type = MessageType.READY_ACK,
        version = PROTOCOL_VERSION,
        from = self.peerId,
        to = remoteCard.agentId,
        sessionId = "",
        id = newId(),
        ts = Instant.now(),
        ttl = 0,
        appProtocol = "",
        appVersion = "",
        payload = ackPayload,
        signature = ""
    )
    writer.write(ackEnv, self)

    return SecureSession(reader, writer, self, key, remoteCard.agentId, remoteCard, ready.sessionId, closeable, opts.cache ?: ReplayCache())
}

/**
 * Checks that an envelope really came from the peer it claims to
 * come from.
 *
 * The signature is the peer's, so the peer id in the "from" field
 * identifies the key that made it. A relay cannot forge it.
 */
fun verifyPeerEnvelope(env: Envelope) {
    if (env.signature.isEmpty()) throw ProtocolException("missing signature")
    val publicKey = env.from.unhex() ?: throw ProtocolException("bad peer id")
    if (!verifyEnvelope(env, publicKey)) {
        throw ProtocolException("protocol: envelope signature invalid")
    }
}

/** Sends a WELCOME that rejects the handshake. */
private fun sendRejected(
    writer: FrameWriter,
    self: KeyPair,
    card: AgentCard,
    remote: String,
    code: String,
    reason: String
) {
    val payload = WelcomePayload(
        card = card,
        capabilities = HelloCapabilities(),
        status = "rejected",
        reason = reason,
        peerNonce = "",
        nonce = newNonce(),
        ephemeral = ""
    ).toMap()
    val env = Envelope(
        type = MessageType.WELCOME,
        version = PROTOCOL_VERSION,
        from = self.peerId,
        to = remote,
        sessionId = "",
        id = newId(),
        ts = Instant.now(),
        ttl = 0,
        appProtocol = "",
        appVersion = "",
        payload = payload,
        signature = ""
    )
    writer.write(env, self)
}
