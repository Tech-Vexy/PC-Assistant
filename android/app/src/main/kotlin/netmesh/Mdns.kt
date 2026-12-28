package netmesh

import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.MulticastSocket
import java.net.NetworkInterface
import java.net.SocketTimeoutException
import java.net.StandardSocketOptions
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * The DNS-SD responder — the Kotlin's share of the contract in
 * `docs/DNSSD.md`.
 *
 * The other four SDKs answer a DNS-SD query themselves, and so does
 * this one. There is no DNS-SD library the JDK could reach one
 * through, and there does not need to be: the contract is RFC 6762
 * (Multicast DNS) and RFC 6763 (DNS-Based Service Discovery), and
 * `java.net.MulticastSocket` is enough to speak it.
 *
 * What the responder does, and why:
 *
 * - It **probes** for the name it wants before it uses it (§8.1), so
 *   two agents cannot both believe they own the same instance name.
 * - It **announces** the records it has won (§8.3), at least twice, a
 *   second apart.
 * - It answers queries for the names it owns, and **defends** them
 *   when another host probes for the same name (§8.1, §8.2).
 * - When a name is contested, the **tiebreak** decides (§8.2): the
 *   lexicographically later records win. The loser waits a second,
 *   tries again, and if it loses again it **renames** (§9).
 * - Unique records carry the **cache-flush bit** (§10.2), so a peer
 *   cache drops what it thought it knew.
 * - On shutdown the responder sends a **goodbye** (§10.1), so the
 *   entry disappears at once instead of lingering for its TTL.
 *
 * The bytes are the contract: `test/mdns_vectors.json` pins them, and
 * the Kotlin is measured against the same file the other four SDKs
 * read.
 *
 * The record layout is deliberately boring: no name compression, four
 * records in one order (PTR, SRV, TXT, A), and no question in a
 * response — RFC 6762 §6 says "Multicast DNS responses MUST NOT
 * contain any questions in the Question Section".
 */
object Mdns {

    /** The DNS-SD service type NetMesh agents advertise. */
    const val SERVICE_TYPE = "_netmesh._tcp"

    /** The mDNS domain. */
    const val DOMAIN = "local."

    /** The service type with the domain, as it appears in a query. */
    const val FULL_SERVICE_TYPE = "_netmesh._tcp.local."

    /** The multicast group every responder joins. */
    const val MULTICAST_GROUP = "224.0.0.251"

    /** The mDNS port. */
    const val MULTICAST_PORT = 5353

    /** The wire-format version an agent advertises in its TXT records. */
    const val PROTOCOL_VERSION = "1.3"

    /** What an agent advertises when it is not told otherwise. */
    const val DEFAULT_TRANSPORTS = "tcp+tls,quic"

    /**
     * The TTL of the records that may change.
     *
     * RFC 6762 §10: "The recommended TTL value for other Multicast DNS
     * resource records is 75 minutes."
     */
    const val TTL_SECONDS = 4500

    /**
     * The TTL of the SRV record.
     *
     * RFC 6762 §10: a record "with a host name contained within the
     * resource record's rdata (e.g., SRV ...)" should have a TTL of
     * 120 seconds.
     */
    const val SRV_TTL_SECONDS = 120

    /** The TTL of the address records. */
    const val HOST_TTL_SECONDS = 120

    /** The longest a TXT record may be. */
    const val MAX_TXT_LENGTH = 255

    /** An IPv4 address record. */
    const val TYPE_A = 1

    /** A pointer record. */
    const val TYPE_PTR = 12

    /** A text record. */
    const val TYPE_TXT = 16

    /** A service record. */
    const val TYPE_SRV = 33

    /** Every record type. RFC 6762 §8.1 uses it in a probe. */
    const val TYPE_ANY = 255

    /** The DNS class every NetMesh record uses. */
    const val CLASS_INET = 1

    /**
     * The cache-flush bit (RFC 6762 §10.2). It is set on a unique
     * record in a response, and never on a shared one.
     */
    const val CACHE_FLUSH_BIT = 0x8000

    /**
     * The unicast-response bit (RFC 6762 §5.4). A question that
     * carries it is answered by unicast, straight back to the querier.
     */
    const val UNICAST_RESPONSE_BIT = 0x8000

    /**
     * The flags of a response: QR (this is a response) and AA (this
     * responder is authoritative for it).
     */
    const val RESPONSE_FLAGS = 0x8400

    /** The longest a DNS label may be. */
    const val MAX_LABEL_LENGTH = 63

    // ----- the names ---------------------------------------------------------

    /**
     * The DNS-SD instance name for a peer.
     *
     * It is "netmesh-" plus the first eight hex characters of the peer
     * id: short enough to read in a packet capture, long enough that
     * two agents on one LAN do not collide.
     */
    fun instanceName(peerId: String): String = "netmesh-${shortPeerId(peerId)}"

    /**
     * The host name a peer's address is published under.
     *
     * It is derived from the peer id rather than from the machine's
     * name, so a responder does not need to know what it is called.
     */
    fun hostName(peerId: String): String = "netmesh-${shortPeerId(peerId)}.$DOMAIN"

    /** The instance name with the service type and the domain. */
    fun instanceFullName(peerId: String): String = "${instanceName(peerId)}.$FULL_SERVICE_TYPE"

    /** The first eight hex characters of a peer id. */
    fun shortPeerId(peerId: String): String =
        if (peerId.length > 8) peerId.substring(0, 8) else peerId

    // ----- the TXT records ----------------------------------------------------

    /**
     * The TXT records an agent advertises.
     *
     * The order is fixed, because the shared vector file pins the list
     * byte for byte: a peer id, the protocol version, the transports,
     * the capabilities, and the protocols it speaks.
     */
    fun txtRecords(
        peerId: String,
        capabilities: List<String> = emptyList(),
        protocols: List<String> = emptyList()
    ): List<String> {
        val out = mutableListOf(
            "peerId=$peerId",
            "v=$PROTOCOL_VERSION",
            "proto=$DEFAULT_TRANSPORTS"
        )
        if (capabilities.isNotEmpty()) out.add("caps=${capabilities.joinToString(",")}")
        if (protocols.isNotEmpty()) out.add("protos=${protocols.joinToString(",")}")
        // A DNS-SD TXT record is 255 bytes at most. The truncation lives
        // here, in the contract, so that every SDK puts the same bytes
        // on the wire.
        return out.map { if (it.length > MAX_TXT_LENGTH) it.substring(0, MAX_TXT_LENGTH) else it }
    }

    /** Pulls a value out of a TXT record list. */
    fun parseTxt(txt: List<String>, key: String): String? {
        val prefix = "$key="
        return txt.firstOrNull { it.startsWith(prefix) }?.substring(prefix.length)
    }

    /** Splits a comma-separated TXT value. */
    fun splitList(value: String): List<String> =
        value.split(",").map { it.trim() }.filter { it.isNotEmpty() }

    /**
     * The record layout of an answer, as a human reads it.
     *
     * The order is PTR, SRV, TXT, A.
     */
    fun answerRecords(
        peerId: String,
        port: Int,
        address: String,
        capabilities: List<String> = emptyList(),
        protocols: List<String> = emptyList()
    ): List<String> {
        val quoted = txtRecords(peerId, capabilities, protocols).map { "\"$it\"" }
        return listOf(
            "PTR $FULL_SERVICE_TYPE -> ${instanceFullName(peerId)}",
            "SRV ${instanceFullName(peerId)} -> $port ${hostName(peerId)}",
            "TXT ${instanceFullName(peerId)} -> [${quoted.joinToString(",")}]",
            "A ${hostName(peerId)} -> $address"
        )
    }

    // ----- the wire format ---------------------------------------------------

    /**
     * Encodes a DNS name into its wire form.
     *
     * Every label is length-prefixed and the name ends with a zero
     * byte. The trailing dot of a fully qualified name is not encoded.
     */
    fun encodeName(name: String): ByteArray {
        val out = Bytes()
        for (label in name.split('.')) {
            if (label.isEmpty()) continue
            val raw = label.toByteArray(Charsets.UTF_8)
            val len = minOf(raw.size, MAX_LABEL_LENGTH)
            out.byte(len)
            out.raw(raw.copyOf(len))
        }
        out.byte(0)
        return out.bytes()
    }

    /**
     * Reads a name out of a DNS message.
     *
     * It returns the name (with its trailing dot) and the offset just
     * past it. Name compression is refused: the contract does not use
     * it, so a message that does is not one of ours.
     */
    fun decodeName(msg: ByteArray, offset: Int): Pair<String, Int> {
        val labels = mutableListOf<String>()
        var off = offset
        while (true) {
            if (off >= msg.size) throw MdnsException("dnssd: the name runs off the end of the message")
            val length = msg[off].toInt() and 0xFF
            if (length == 0) {
                off += 1
                break
            }
            if (length and 0xC0 != 0) throw MdnsException("dnssd: name compression is not supported")
            if (length > MAX_LABEL_LENGTH) throw MdnsException("dnssd: a label of $length bytes is too long")
            off += 1
            if (off + length > msg.size) throw MdnsException("dnssd: the name runs off the end of the message")
            labels.add(String(msg, off, length, Charsets.UTF_8))
            off += length
        }
        return Pair(labels.joinToString(".") + ".", off)
    }

    /**
     * Reads a name out of a DNS message, following compression
     * pointers.
     *
     * A responder has to be able to read what a foreign implementation
     * sent it.
     */
    fun decodeNameAny(msg: ByteArray, offset: Int): Pair<String, Int> {
        val labels = mutableListOf<String>()
        var off = offset
        var hops = 0
        while (true) {
            if (off >= msg.size) throw MdnsException("dnssd: the name runs off the end of the message")
            val length = msg[off].toInt() and 0xFF
            if (length == 0) {
                off += 1
                break
            }
            if (length and 0xC0 == 0xC0) {
                if (off + 1 >= msg.size) throw MdnsException("dnssd: a compression pointer runs off the end")
                val ptr = (((msg[off].toInt() and 0xFF) shl 8) or (msg[off + 1].toInt() and 0xFF)) and 0x3FFF
                hops += 1
                if (hops > 16) throw MdnsException("dnssd: too many compression pointers")
                if (ptr >= msg.size) throw MdnsException("dnssd: a compression pointer points outside")
                val name = decodeNameAny(msg, ptr).first
                labels.add(name.trimEnd('.'))
                off += 2
                return Pair(labels.joinToString(".") + ".", off)
            }
            if (length and 0xC0 != 0) throw MdnsException("dnssd: unknown label type 0x%02x".format(length))
            if (length > MAX_LABEL_LENGTH) throw MdnsException("dnssd: a label of $length bytes is too long")
            off += 1
            if (off + length > msg.size) throw MdnsException("dnssd: the name runs off the end of the message")
            labels.add(String(msg, off, length, Charsets.UTF_8))
            off += length
        }
        return Pair(labels.joinToString(".") + ".", off)
    }

    /** Encodes a list of TXT records into one TXT record's data. */
    fun encodeTxt(records: List<String>): ByteArray {
        val out = Bytes()
        for (record in records) {
            val raw = record.toByteArray(Charsets.UTF_8)
            val len = minOf(raw.size, 255)
            out.byte(len)
            out.raw(raw.copyOf(len))
        }
        return out.bytes()
    }

    /** The rdata of an SRV record: priority, weight, port, target. */
    internal fun srvRdata(port: Int, target: String): ByteArray {
        val out = Bytes()
        out.u16(0)
        out.u16(0)
        out.u16(port)
        out.raw(encodeName(target))
        return out.bytes()
    }

    /** Writes one resource record. */
    fun encodeRecord(record: MdnsRecord): ByteArray {
        val out = Bytes()
        out.raw(encodeName(record.name))
        out.u16(record.rtype)
        out.u16(record.rclass)
        out.u32(record.ttl)
        out.u16(record.rdata.size)
        out.raw(record.rdata)
        return out.bytes()
    }

    /** The canonical DNS-SD query for the NetMesh service type. */
    fun queryBytes(): ByteArray {
        val out = Bytes()
        out.u16(0) // id
        out.u16(0) // flags: a standard query
        out.u16(1) // one question
        out.u16(0) // no answers
        out.u16(0) // no authority records
        out.u16(0) // no additional records
        out.raw(encodeName(FULL_SERVICE_TYPE))
        out.u16(TYPE_PTR)
        out.u16(CLASS_INET)
        return out.bytes()
    }

    /**
     * The probe query of RFC 6762 §8.1 for one name.
     *
     * The question asks for every record type under that name, with
     * the unicast-response bit set so that whoever owns the name can
     * answer at once. The records the responder *wants* go in the
     * authority section: that is how two hosts that probe at the same
     * time break the tie (§8.2).
     *
     * The proposed records carry a TTL of zero: they are proposed, not
     * owned.
     */
    fun probeBytes(name: String, records: List<MdnsRecord>): ByteArray {
        val out = Bytes()
        out.u16(0) // id
        out.u16(0) // flags: a standard query
        out.u16(1) // one question
        out.u16(0) // no answers
        out.u16(records.size) // the proposed records
        out.u16(0) // no additional records
        out.raw(encodeName(name))
        out.u16(TYPE_ANY)
        out.u16(CLASS_INET or UNICAST_RESPONSE_BIT)
        for (record in records) {
            val proposed = MdnsRecord(
                record.name,
                record.rtype,
                record.serviceClass(),
                0,
                record.rdata
            )
            out.raw(encodeRecord(proposed))
        }
        return out.bytes()
    }

    /** A response with no question and the given records in the answer. */
    fun unsolicited(records: List<MdnsRecord>): ByteArray {
        val out = Bytes()
        out.u16(0) // id
        out.u16(RESPONSE_FLAGS)
        out.u16(0) // no questions
        out.u16(records.size)
        out.u16(0)
        out.u16(0)
        for (record in records) out.raw(encodeRecord(record))
        return out.bytes()
    }

    /** The unsolicited announcement of RFC 6762 §8.3. */
    fun announcementBytes(service: MdnsService): ByteArray = unsolicited(service.records())

    /**
     * The goodbye packet of RFC 6762 §10.1.
     *
     * The same records, with a TTL of zero, so a peer cache drops them
     * at once instead of keeping them for their TTL.
     */
    fun goodbyeBytes(service: MdnsService): ByteArray =
        unsolicited(service.records().map { it.withTtl(0L) })

    /**
     * The answer to a query.
     *
     * The answer carries no question (§6), and the records the querier
     * already knows are left out (§7.1). When nothing is left to say,
     * the answer is empty.
     */
    fun answerBytes(query: ByteArray, service: MdnsService): ByteArray {
        val parsed = parseMessage(query)
        val all = service.records()
        val records = suppressKnown(answersFor(service, all, parsed.questions), parsed.answers)
        if (records.isEmpty()) return ByteArray(0)
        val out = Bytes()
        out.u16(parsed.ident)
        out.u16(RESPONSE_FLAGS)
        out.u16(0) // no questions
        out.u16(records.size)
        out.u16(0)
        out.u16(0)
        for (record in records) out.raw(encodeRecord(record))
        return out.bytes()
    }

    /**
     * The records of a service that answer the questions.
     *
     * RFC 6762 §6 gives the rule: the name must match, and the type
     * must match unless the question asks for ANY. RFC 6763 §12.1
     * adds the DNS-SD rule: a PTR answer carries the SRV and the TXT
     * of the instance it points at, and the address record the SRV
     * names.
     */
    fun answersFor(
        service: MdnsService,
        all: List<MdnsRecord>,
        questions: List<MdnsQuestion>
    ): List<MdnsRecord> {
        val out = mutableListOf<MdnsRecord>()
        val instance = service.instanceFullName().lowercase()
        val host = service.host.lowercase()
        for (question in questions) {
            val name = question.name.lowercase()
            if (name == FULL_SERVICE_TYPE.lowercase()) {
                if (question.qtype != TYPE_PTR && question.qtype != TYPE_ANY) continue
                out.addAll(all)
            } else if (name == instance) {
                if (question.qtype != TYPE_SRV && question.qtype != TYPE_TXT && question.qtype != TYPE_ANY) continue
                out.addAll(all.filter { it.rtype != TYPE_PTR })
            } else if (name == host) {
                if (question.qtype != TYPE_A && question.qtype != TYPE_ANY) continue
                out.addAll(all.filter { it.rtype == TYPE_A })
            }
        }
        return out
    }

    /**
     * Drops the records the querier already has.
     *
     * RFC 6762 §7.1: "A Multicast DNS responder MUST NOT answer a
     * Multicast DNS query if the answer it would give is already
     * included in the Answer Section with an RR TTL at least half the
     * correct value."
     */
    fun suppressKnown(ours: List<MdnsRecord>, known: List<MdnsRecord>): List<MdnsRecord> {
        if (known.isEmpty()) return ours
        return ours.filter { !isKnown(it, known) }
    }

    /** Whether the querier already has this record. */
    fun isKnown(record: MdnsRecord, known: List<MdnsRecord>): Boolean = known.any { other ->
        other.name == record.name &&
            other.rtype == record.rtype &&
            other.serviceClass() == record.serviceClass() &&
            other.rdata.contentEquals(record.rdata) &&
            other.ttl * 2 >= record.ttl
    }

    /**
     * Compares two sets of records the way RFC 6762 §8.2 says.
     *
     * It returns 1 when ours is lexicographically later — ours wins the
     * tiebreak and the other host must defer — and -1 when ours is
     * earlier, in which case we are the one who must defer. It returns
     * 0 when the two sets are identical, which is not a conflict at
     * all.
     */
    fun compareRecords(ours: List<MdnsRecord>, theirs: List<MdnsRecord>): Int {
        val a = sortedRecords(ours)
        val b = sortedRecords(theirs)
        for (index in 0 until minOf(a.size, b.size)) {
            val compared = compareRecord(a[index], b[index])
            if (compared != 0) return compared
        }
        return when {
            a.size > b.size -> 1
            a.size < b.size -> -1
            else -> 0
        }
    }

    /** Compares two records: the class, then the type, then the rdata. */
    fun compareRecord(a: MdnsRecord, b: MdnsRecord): Int {
        if (a.serviceClass() != b.serviceClass()) {
            return if (a.serviceClass() > b.serviceClass()) 1 else -1
        }
        if (a.rtype != b.rtype) {
            return if (a.rtype > b.rtype) 1 else -1
        }
        // The bytes are read as unsigned values, which is what the RFC
        // asks for: "it is vital that the bytes are interpreted as
        // UNSIGNED values in the range 0-255".
        for (index in 0 until minOf(a.rdata.size, b.rdata.size)) {
            val left = a.rdata[index].toInt() and 0xFF
            val right = b.rdata[index].toInt() and 0xFF
            if (left != right) return if (left > right) 1 else -1
        }
        return when {
            a.rdata.size > b.rdata.size -> 1
            a.rdata.size < b.rdata.size -> -1
            else -> 0
        }
    }

    /** The records in the order the RFC compares them in. */
    fun sortedRecords(records: List<MdnsRecord>): List<MdnsRecord> =
        records.sortedWith { a, b -> compareRecord(a, b) }

    /**
     * Whether two records are in conflict.
     *
     * RFC 6762 §9: "A conflict occurs when a Multicast DNS responder
     * has a unique record for which it is currently authoritative, and
     * it receives a Multicast DNS response message containing a record
     * with the same name, rrtype and rrclass, but inconsistent rdata."
     */
    fun conflicting(ours: MdnsRecord, theirs: MdnsRecord): Boolean =
        ours.name == theirs.name &&
            ours.rtype == theirs.rtype &&
            ours.serviceClass() == theirs.serviceClass() &&
            !ours.rdata.contentEquals(theirs.rdata)

    /** The answer to a query, for a service described by its parts. */
    fun responseBytes(
        query: ByteArray,
        peerId: String,
        port: Int,
        address: String,
        capabilities: List<String> = emptyList(),
        protocols: List<String> = emptyList()
    ): ByteArray = answerBytes(query, MdnsService(peerId, port, address, capabilities, protocols))

    /** The answer to a parsed query. */
    fun buildResponse(
        query: MdnsQuery,
        peerId: String,
        port: Int,
        address: String,
        capabilities: List<String> = emptyList(),
        protocols: List<String> = emptyList()
    ): ByteArray = answerBytes(query.question, MdnsService(peerId, port, address, capabilities, protocols))

    /** Decodes a hex string into bytes. */
    fun hexDecode(text: String): ByteArray? {
        if (text.length % 2 != 0) return null
        val out = ByteArray(text.length / 2)
        for (index in out.indices) {
            val high = Character.digit(text[index * 2], 16)
            val low = Character.digit(text[index * 2 + 1], 16)
            if (high < 0 || low < 0) return null
            out[index] = ((high * 16 + low).toByte())
        }
        return out
    }

    /** Turns an IPv4 address into the four bytes of an A record's rdata. */
    fun addressToBytes(address: String): ByteArray {
        val parts = address.split(".")
        if (parts.size != 4) throw MdnsException("dnssd: $address is not an IPv4 address")
        val out = ByteArray(4)
        for (index in 0 until 4) {
            val value = parts[index].toIntOrNull()
                ?: throw MdnsException("dnssd: $address is not an IPv4 address")
            if (value < 0 || value > 255) throw MdnsException("dnssd: $address is not an IPv4 address")
            out[index] = value.toByte()
        }
        return out
    }

    /**
     * Removes the cache-flush bit from every record in a message.
     *
     * RFC 6762 §10.2: "The cache-flush bit MUST NOT be set in any
     * resource records in a response message sent in legacy unicast
     * responses to UDP ports other than 5353."
     */
    fun stripFlush(packet: ByteArray): ByteArray {
        val out = packet.copyOf()
        val parsed = try {
            parseMessage(out)
        } catch (e: MdnsException) {
            return out
        }
        var off = 12
        parsed.questions.forEach {
            off = try {
                decodeNameAny(out, off).second + 4
            } catch (e: MdnsException) {
                return out
            }
        }
        val sections = listOf(parsed.answers, parsed.authorities, parsed.additionals)
        for (section in sections) {
            section.forEach {
                off = try {
                    decodeNameAny(out, off).second
                } catch (e: MdnsException) {
                    return out
                }
                if (off + 10 > out.size) return out
                out[off + 2] = (out[off + 2].toInt() and 0x7F).toByte()
                // After the name come the type (2 bytes), the class (2),
                // the TTL (4) and the rdata length (2).
                val rdlen = out.u16(off + 8)
                off += 10 + rdlen
            }
        }
        return out
    }

    /**
     * Reads a DNS message.
     *
     * Name compression is followed, because a responder has to be able
     * to read what a foreign implementation sent it. The rdata of a
     * PTR and of an SRV is normalised — the names inside it are
     * written out uncompressed — because the tiebreak of RFC 6762 §8.2
     * compares rdata "without regard for meaning or structure".
     */
    fun parseMessage(msg: ByteArray): MdnsMessage {
        if (msg.size < 12) throw MdnsException("dnssd: the message is too short for a header")
        val out = MdnsMessage(
            msg.u16(0),
            msg.u16(2),
            emptyList(),
            emptyList(),
            emptyList(),
            emptyList()
        )
        val qdcount = msg.u16(4)
        val ancount = msg.u16(6)
        val nscount = msg.u16(8)
        val arcount = msg.u16(10)

        var off = 12
        val questions = mutableListOf<MdnsQuestion>()
        repeat(qdcount) {
            val decoded = decodeNameAny(msg, off)
            val name = decoded.first
            val next = decoded.second
            if (next + 4 > msg.size) throw MdnsException("dnssd: the question runs off the end")
            questions.add(MdnsQuestion(name, msg.u16(next), msg.u16(next + 2)))
            off = next + 4
        }
        var parsed = parseRecords(msg, off, ancount)
        val answers = parsed.first
        off = parsed.second
        parsed = parseRecords(msg, off, nscount)
        val authorities = parsed.first
        off = parsed.second
        parsed = parseRecords(msg, off, arcount)
        val additionals = parsed.first

        return out.copy(
            questions = questions,
            answers = answers,
            authorities = authorities,
            additionals = additionals
        )
    }

    /** Reads count records. */
    private fun parseRecords(msg: ByteArray, start: Int, count: Int): Pair<List<MdnsRecord>, Int> {
        val out = mutableListOf<MdnsRecord>()
        var off = start
        repeat(count) {
            val decoded = decodeNameAny(msg, off)
            val name = decoded.first
            val next = decoded.second
            if (next + 10 > msg.size) throw MdnsException("dnssd: a record runs off the end of the message")
            val rtype = msg.u16(next)
            val rclass = msg.u16(next + 2)
            val ttl = msg.u32(next + 4)
            val rdlen = msg.u16(next + 8)
            val dataStart = next + 10
            if (dataStart + rdlen > msg.size) throw MdnsException("dnssd: a record's data runs off the end")
            val rdata = msg.copyOfRange(dataStart, dataStart + rdlen)
            out.add(
                MdnsRecord(
                    name,
                    rtype,
                    rclass,
                    ttl,
                    normalizeRdata(msg, rtype, rdata, dataStart)
                )
            )
            off = dataStart + rdlen
        }
        return Pair(out, off)
    }

    /**
     * Writes the names inside a record's data out uncompressed.
     *
     * RFC 6762 §8.2: "In the case of resource records containing rdata
     * that is subject to name compression, the names MUST be
     * uncompressed before comparison."
     */
    fun normalizeRdata(msg: ByteArray, rtype: Int, rdata: ByteArray, rdataOffset: Int): ByteArray {
        if (rtype == TYPE_PTR) {
            try {
                return encodeName(decodeNameAny(msg, rdataOffset).first)
            } catch (e: MdnsException) {
                return rdata
            }
        }
        if (rtype == TYPE_SRV && rdata.size >= 7) {
            try {
                val name = decodeNameAny(msg, rdataOffset + 6).first
                val out = ByteArrayOutputStream()
                out.write(rdata, 0, 6)
                out.write(encodeName(name))
                return out.toByteArray()
            } catch (e: MdnsException) {
                return rdata
            }
        }
        return rdata
    }

    /**
     * Reads the header and the first question of a query.
     *
     * It refuses a message that is not a query, and a message with
     * anything other than exactly one question.
     */
    fun parseQuery(msg: ByteArray): MdnsQuery {
        val parsed = parseMessage(msg)
        if (parsed.isResponse()) throw MdnsException("dnssd: the message is a response, not a query")
        if (parsed.questions.size != 1) {
            throw MdnsException("dnssd: the query has ${parsed.questions.size} questions, expected 1")
        }
        val decoded = decodeNameAny(msg, 12)
        val question = parsed.questions[0]
        return MdnsQuery(
            parsed.ident,
            question.name,
            question.qtype,
            question.qclass,
            msg.copyOfRange(12, decoded.second + 4)
        )
    }

    /** Reads the strings out of a TXT record's data. */
    fun decodeTxt(rdata: ByteArray): List<String> {
        val out = mutableListOf<String>()
        var off = 0
        while (off < rdata.size) {
            val len = rdata[off].toInt() and 0xFF
            off += 1
            if (off + len > rdata.size) break
            out.add(String(rdata, off, len, Charsets.UTF_8))
            off += len
        }
        return out
    }

    /**
     * The address of this host on its outbound interface.
     *
     * No packet is sent: a UDP connect only picks the route.
     */
    fun primaryAddress(): String = try {
        DatagramSocket().use { socket ->
            socket.connect(InetSocketAddress("192.0.2.1", 9))
            socket.localAddress?.hostAddress ?: "127.0.0.1"
        }
    } catch (e: Exception) {
        "127.0.0.1"
    }
}

/** One DNS resource record. */
class MdnsRecord(
    /** The record's owner name, with its trailing dot. */
    val name: String,
    /** The record type. */
    val rtype: Int,
    /** The record class, possibly with the cache-flush bit. */
    val rclass: Int,
    /** The record's time to live, in seconds. */
    val ttl: Long,
    /** The record's data, exactly as it goes on the wire. */
    val rdata: ByteArray
) {

    /**
     * The class with the cache-flush bit masked off.
     *
     * RFC 6762 §10.2: "the cache-flush bit is NOT part of the resource
     * record class".
     */
    fun serviceClass(): Int = rclass and Mdns.CACHE_FLUSH_BIT.inv()

    /** Whether the cache-flush bit is set on this record. */
    fun isFlush(): Boolean = (rclass and Mdns.CACHE_FLUSH_BIT) != 0

    /** The same record with a different TTL — for the goodbye packet. */
    fun withTtl(seconds: Long): MdnsRecord = MdnsRecord(name, rtype, rclass, seconds, rdata)

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is MdnsRecord) return false
        return name == other.name &&
            rtype == other.rtype &&
            rclass == other.rclass &&
            ttl == other.ttl &&
            rdata.contentEquals(other.rdata)
    }

    override fun hashCode(): Int {
        var result = name.hashCode()
        result = 31 * result + rtype
        result = 31 * result + rclass
        result = 31 * result + ttl.hashCode()
        result = 31 * result + rdata.contentHashCode()
        return result
    }

    override fun toString(): String = "MdnsRecord($name, type=$rtype, class=$rclass, ttl=$ttl)"
}

/**
 * What a responder advertises.
 *
 * The instance name and the host name are separate fields because a
 * responder that loses a name conflict renames itself: RFC 6762 §9
 * says the loser must "cease using the name, and reconfigure".
 */
class MdnsService(
    /** This agent's identity. */
    val peerId: String,
    /** The port a finder should dial. */
    val port: Int,
    /** The address this service is published under. */
    val address: String,
    /** What this agent says it can do. */
    val capabilities: List<String> = emptyList(),
    /** What this agent says it speaks. */
    val protocols: List<String> = emptyList(),
    /** The DNS-SD instance name: "netmesh-039fb81d". */
    val instance: String = Mdns.instanceName(peerId),
    /** The host name the SRV record points at. */
    val host: String = Mdns.hostName(peerId)
) {

    private val addressBytes = Mdns.addressToBytes(address)

    /**
     * The service with a new instance name, for a responder that has
     * lost a name conflict.
     *
     * RFC 6762 §9 suggests "appending the digit '2' to the name, or
     * incrementing a number at the end of the name if one is already
     * present". This appends " (2)", " (3)" and so on, and moves the
     * host name with it — the address record is unique too, so it
     * would conflict just the same.
     */
    fun renamed(n: Int): MdnsService {
        val name = "$instance ($n)"
        return MdnsService(peerId, port, address, capabilities, protocols, name, "$name.${Mdns.DOMAIN}")
    }

    /** The instance name with the service type and the domain. */
    fun instanceFullName(): String = "$instance.${Mdns.FULL_SERVICE_TYPE}"

    /** The TXT record list this service advertises. */
    fun txt(): List<String> = Mdns.txtRecords(peerId, capabilities, protocols)

    /**
     * The four records this service advertises.
     *
     * The PTR is a *shared* record, so it never carries the
     * cache-flush bit. The SRV, the TXT and the A are unique, so they
     * do.
     */
    fun records(): List<MdnsRecord> {
        val instance = instanceFullName()
        return listOf(
            MdnsRecord(
                Mdns.FULL_SERVICE_TYPE,
                Mdns.TYPE_PTR,
                Mdns.CLASS_INET,
                Mdns.TTL_SECONDS.toLong(),
                Mdns.encodeName(instance)
            ),
            MdnsRecord(
                instance,
                Mdns.TYPE_SRV,
                Mdns.CLASS_INET or Mdns.CACHE_FLUSH_BIT,
                Mdns.SRV_TTL_SECONDS.toLong(),
                Mdns.srvRdata(port, host)
            ),
            MdnsRecord(
                instance,
                Mdns.TYPE_TXT,
                Mdns.CLASS_INET or Mdns.CACHE_FLUSH_BIT,
                Mdns.TTL_SECONDS.toLong(),
                Mdns.encodeTxt(txt())
            ),
            MdnsRecord(
                host,
                Mdns.TYPE_A,
                Mdns.CLASS_INET or Mdns.CACHE_FLUSH_BIT,
                Mdns.HOST_TTL_SECONDS.toLong(),
                addressBytes
            )
        )
    }

    /**
     * The records whose owner name is the given name.
     *
     * The PTR is not in the set: it is shared, so it is not probed for
     * and not defended.
     */
    fun uniqueRecords(name: String): List<MdnsRecord> =
        records().filter { it.name == name && it.rtype != Mdns.TYPE_PTR }
}

/** One question of a DNS message. */
class MdnsQuestion(
    /** The question's name, with its trailing dot. */
    val name: String,
    /** The question's record type. */
    val qtype: Int,
    /** The question's class, possibly with the unicast-response bit. */
    val qclass: Int
) {
    /** Whether the question asks for a unicast reply (§5.4). */
    fun wantsUnicast(): Boolean = (qclass and Mdns.UNICAST_RESPONSE_BIT) != 0
}

/** A parsed DNS message. */
class MdnsMessage(
    /** The transaction id. */
    val ident: Int,
    /** The header flags. */
    val flags: Int,
    /** The questions asked. */
    val questions: List<MdnsQuestion>,
    /** The records in the answer section. */
    val answers: List<MdnsRecord>,
    /**
     * The records in the authority section.
     *
     * A probe puts the records it wants here (RFC 6762 §8.2).
     */
    val authorities: List<MdnsRecord>,
    /** The records in the additional section. */
    val additionals: List<MdnsRecord>
) {
    /** Whether the message is a response rather than a query. */
    fun isResponse(): Boolean = (flags and 0x8000) != 0

    /**
     * Whether the message is a probe.
     *
     * RFC 6762 §8.2: "A probe query can be distinguished from a
     * normal query by the fact that a probe query contains a proposed
     * record in the Authority Section that answers the question in
     * the Question Section."
     */
    fun isProbe(): Boolean = !isResponse() && authorities.isNotEmpty()

    /** The same message with other sections. */
    fun copy(
        questions: List<MdnsQuestion> = this.questions,
        answers: List<MdnsRecord> = this.answers,
        authorities: List<MdnsRecord> = this.authorities,
        additionals: List<MdnsRecord> = this.additionals
    ): MdnsMessage = MdnsMessage(ident, flags, questions, answers, authorities, additionals)
}

/** A parsed DNS question. */
class MdnsQuery(
    /** The transaction id. */
    val id: Int,
    /** The question's name. */
    val name: String,
    /** The question's record type. */
    val qtype: Int,
    /** The question's class. */
    val qclass: Int,
    /** The raw question section. */
    val question: ByteArray
)

/** The states a responder moves through. */
const val MDNS_STATE_PROBING = "probing"
const val MDNS_STATE_ANNOUNCING = "announcing"
const val MDNS_STATE_ESTABLISHED = "established"
const val MDNS_STATE_CLOSED = "closed"

/**
 * The options a responder is built with.
 */
class MdnsResponderOptions(
    /** This agent's identity. */
    val peerId: String,
    /** The port this agent's transport listens on. */
    val port: Int,
    /**
     * The address to publish.
     *
     * It is null when the responder is not told, and then the
     * responder publishes the address of the host's outbound
     * interface — the one a peer would actually be able to dial.
     */
    var address: String? = null,
    /** What this agent says it can do. */
    var capabilities: List<String> = emptyList(),
    /** What this agent says it speaks. */
    var protocols: List<String> = emptyList(),
    /** The host to listen on. */
    var host: String = "0.0.0.0",
    /** The port to listen on. Zero means any free port. */
    var mdnsPort: Int = Mdns.MULTICAST_PORT,
    /** Whether to join the mDNS group. */
    var multicast: Boolean = true,
    /**
     * How long to wait before the first probe, in milliseconds.
     *
     * It is null when the responder is not told, and then the wait is
     * a random 0-250 ms: RFC 6762 §8.1 wants a pile of hosts waking
     * together not to all probe at the same instant.
     */
    var probeDelay: Long? = null,
    /** The gap between two probes, in milliseconds. */
    var probeInterval: Long = 250,
    /** How many probes to send. */
    var probeCount: Int = 3,
    /** The gap between the two announcements, in milliseconds. */
    var announceInterval: Long = 1000,
    /**
     * How long to wait before probing again after losing the tiebreak,
     * in milliseconds.
     */
    var deferDelay: Long = 1000,
    /**
     * Called when the responder hears a DNS-SD response for a service
     * that is not its own.
     *
     * The peer id comes out of the TXT records, the port out of the
     * SRV record and the address out of the A record, and the hook is
     * given the peer id and the address as "host:port".
     *
     * This is how a peer table is filled: the responder's socket is on
     * the mDNS group, so it hears the other hosts' announcements as
     * well as sending its own.
     */
    var onPeer: ((String, String) -> Unit)? = null
)

/**
 * Advertises this agent over multicast DNS, the RFC 6762 way.
 *
 * The responder is the dependency-free half of discovery: there is no
 * DNS-SD library here, so it encodes the packets itself — byte for
 * byte the packets the shared vector pins.
 */
class MdnsResponder(
    /** The options the responder was built with. */
    val options: MdnsResponderOptions
) : Closeable {

    private val lock = Object()
    private val running = AtomicBoolean(false)
    private val probeCount = AtomicInteger(0)
    private val announcementCount = AtomicInteger(0)
    private val answerCount = AtomicInteger(0)
    private val defenseCount = AtomicInteger(0)
    private val conflictCount = AtomicInteger(0)
    private val renameCount = AtomicInteger(0)

    private var service: MdnsService = MdnsService(
        options.peerId,
        options.port,
        options.address ?: "127.0.0.1",
        options.capabilities,
        options.protocols
    )
    private var base: MdnsService = service
    private var outcome = false
    private var deferred = false
    private var delay = 0L
    private var phase = MDNS_STATE_PROBING

    @Volatile
    private var socket: MulticastSocket? = null

    @Volatile
    private var bound = 0

    private var reader: Thread? = null
    private var progress: Thread? = null

    /** The port the responder is actually bound to. */
    fun boundPort(): Int = bound

    /**
     * The TXT records this responder advertises.
     *
     * The same list the responder puts on the wire: a peer id, the
     * protocol version, the transports, and — when the agent has them
     * — the capabilities and the protocols.
     */
    fun txt(): List<String> = Mdns.txtRecords(options.peerId, options.capabilities, options.protocols)

    /** The address this responder publishes. */
    fun address(): String = options.address ?: service.address

    /** Where the responder is in the startup sequence. */
    fun state(): String = synchronized(lock) { phase }

    /**
     * The service as it stands now — or null while the responder is
     * still probing for the name.
     *
     * A responder that is still probing is not authoritative for the
     * name yet, so it has nothing to answer with (RFC 6762 §6).
     */
    private fun currentService(): MdnsService? = synchronized(lock) {
        if (phase == MDNS_STATE_PROBING) null else service
    }

    /**
     * The instance name the responder is using now.
     *
     * After a conflict the name may have changed: RFC 6762 §9 says
     * the loser of a name clash has to take a new name.
     */
    fun instanceName(): String = synchronized(lock) { service.instance }

    /** How many probe queries the responder has sent. */
    fun probes(): Int = probeCount.get()

    /** How many announcements the responder has sent. */
    fun announcements(): Int = announcementCount.get()

    /** How many answers the responder has sent. */
    fun answers(): Int = answerCount.get()

    /** How many times the responder has defended a name it owns. */
    fun defenses(): Int = defenseCount.get()

    /** How many conflicts the responder has seen. */
    fun conflicts(): Int = conflictCount.get()

    /** How many times the responder has renamed itself. */
    fun renames(): Int = renameCount.get()

    /**
     * Starts answering.
     */
    fun start(): MdnsResponder {
        if (running.getAndSet(true)) return this
        val sock = try {
            MulticastSocket(null)
        } catch (e: Exception) {
            running.set(false)
            throw MdnsException("dnssd: the socket could not be made: ${e.message}")
        }
        try {
            sock.reuseAddress = true
            sock.bind(InetSocketAddress(options.host, options.mdnsPort))
            sock.soTimeout = 100
            // The loopback is on: a responder on this machine has to
            // hear its own announcements, and two responders on one
            // machine have to be able to see each other.
            //
            // The JDK's `setLoopbackMode` is a trap — its argument is the
            // *disable* flag, so `setLoopbackMode(true)` turns the
            // loopback off — and it is deprecated besides. The socket
            // option says what it means: `IP_MULTICAST_LOOP` is true
            // when the loopback is on. The Go's
            // `SetMulticastLoopback(true)` and the Rust's
            // `set_multicast_loop_v4(true)` say the same thing.
            sock.setOption(StandardSocketOptions.IP_MULTICAST_LOOP, true)
            sock.timeToLive = 255
            if (options.multicast) {
                joinTheGroup(sock)
            }
            bound = sock.localPort
            socket = sock

            // The address to publish is only known once the socket is
            // bound: a responder that was not told one publishes the
            // address of the host's outbound interface.
            val published = options.address ?: Mdns.primaryAddress()
            synchronized(lock) {
                service = MdnsService(
                    options.peerId,
                    options.port,
                    published,
                    options.capabilities,
                    options.protocols
                )
                base = service
            }

            val readerThread = Thread { readLoop() }
            readerThread.isDaemon = true
            readerThread.name = "netmesh-mdns-reader"
            reader = readerThread
            readerThread.start()

            val progressThread = Thread { progressLoop() }
            progressThread.isDaemon = true
            progressThread.name = "netmesh-mdns-progress"
            progress = progressThread
            progressThread.start()
            return this
        } catch (e: Exception) {
            // A responder that could not start is not a responder: the
            // socket is closed and the state says so, so a later
            // `close` does not try to say goodbye for a service that
            // never existed.
            running.set(false)
            runCatching { sock.close() }
            synchronized(lock) { phase = MDNS_STATE_CLOSED }
            if (e is MdnsException) throw e
            throw MdnsException("dnssd: the responder could not start: ${e.message}")
        }
    }

    /**
     * Stops answering, saying goodbye on the way out.
     *
     * The goodbye packet is what makes the service disappear from
     * every peer cache at once, instead of lingering for the length of
     * its TTL.
     */
    override fun close() {
        if (!running.getAndSet(false)) return
        val goodbye = try {
            Mdns.goodbyeBytes(synchronized(lock) { service })
        } catch (e: MdnsException) {
            ByteArray(0)
        }
        if (goodbye.isNotEmpty()) {
            sendTo(goodbye, InetSocketAddress(groupAddress(), Mdns.MULTICAST_PORT))
        }
        synchronized(lock) { phase = MDNS_STATE_CLOSED }
        try {
            socket?.close()
        } catch (e: Exception) {
            // The socket is going away anyway.
        }
        reader?.join(500)
        progress?.join(500)
    }

    // ----- the sockets --------------------------------------------------------

    /**
     * Joins the mDNS group on every interface that can carry it.
     *
     * A host that cannot multicast at all still gets a responder — it
     * just does not hear the group. The interface list is walked
     * because a host with a VPN and a Wi-Fi has more than one, and the
     * group has to be joined on each of them.
     */
    private fun joinTheGroup(sock: MulticastSocket) {
        val group = groupAddress()
        val interfaces = try {
            NetworkInterface.getNetworkInterfaces().toList()
        } catch (e: Exception) {
            emptyList()
        }
        var joined = false
        for (nic in interfaces) {
            if (nic.isLoopback || !nic.supportsMulticast()) continue
            try {
                sock.joinGroup(InetSocketAddress(group, 0), nic)
                joined = true
            } catch (e: Exception) {
                // This interface cannot carry the group; another one may.
            }
        }
        if (!joined) {
            try {
                @Suppress("DEPRECATION")
                sock.joinGroup(group)
            } catch (e: Exception) {
                // The host cannot multicast. The responder still answers
                // the questions that arrive at its own port.
            }
        }
    }

    /** The mDNS group as an address. */
    private fun groupAddress(): InetAddress = try {
        InetAddress.getByName(Mdns.MULTICAST_GROUP)
    } catch (e: Exception) {
        InetAddress.getByName("224.0.0.251")
    }

    /** Sends a packet. */
    private fun sendTo(packet: ByteArray, target: InetSocketAddress) {
        val sock = socket ?: return
        try {
            sock.send(DatagramPacket(packet, packet.size, target))
        } catch (e: Exception) {
            // A packet that cannot be sent is not worth stopping for.
        }
    }

    // ----- the reader ---------------------------------------------------------

    /**
     * Reads the packets that arrive and deals with them.
     *
     * The socket has a timeout, so the loop ticks: that is how the
     * responder notices that it has been closed.
     */
    private fun readLoop() {
        val sock = socket ?: return
        val buffer = ByteArray(4096)
        while (running.get()) {
            val packet = DatagramPacket(buffer, buffer.size)
            try {
                sock.receive(packet)
            } catch (e: SocketTimeoutException) {
                continue
            } catch (e: Exception) {
                if (!running.get()) return
                continue
            }
            val data = packet.data.copyOf(packet.length)
            handlePacket(data, packet.address, packet.port)
        }
    }

    /**
     * Deals with one packet.
     */
    private fun handlePacket(data: ByteArray, source: InetAddress, sourcePort: Int) {
        val parsed = try {
            Mdns.parseMessage(data)
        } catch (e: MdnsException) {
            return
        }
        if (parsed.isResponse()) {
            handleResponse(parsed)
            return
        }
        handleQuery(data, parsed, source, sourcePort)
    }

    /**
     * Answers a question, or defends a name.
     */
    private fun handleQuery(data: ByteArray, parsed: MdnsMessage, source: InetAddress, sourcePort: Int) {
        if (parsed.isProbe()) {
            handleProbe(parsed, source, sourcePort)
            return
        }
        // RFC 6762 §6: a response may only carry records "for which that
        // responder is explicitly authoritative". While we are still
        // probing, the name is not ours yet — so we do not answer. A
        // responder that answered with records it had not won would
        // look to the other side like a claim on the name, and the two
        // would rename into each other.
        val current = currentService() ?: return
        val answer = try {
            Mdns.answerBytes(data, current)
        } catch (e: MdnsException) {
            return
        }
        if (answer.isEmpty()) return
        // RFC 6762 §10.2: "The cache-flush bit MUST NOT be set in any
        // resource records in a response message sent in legacy unicast
        // responses to UDP ports other than 5353."
        val payload = if (sourcePort != Mdns.MULTICAST_PORT) Mdns.stripFlush(answer) else answer
        answerCount.incrementAndGet()
        sendTo(payload, replyTarget(parsed, source, sourcePort))
    }

    /**
     * Deals with a probe for one of our names.
     *
     * RFC 6762 §8.2: "When a host that is probing for a record sees
     * another host issue a query for the same record, it consults the
     * Authority Section of that query. If it finds any resource
     * record(s) there which answers the query, then it compares the
     * data of that (those) resource record(s) with its own tentative
     * data."
     */
    private fun handleProbe(parsed: MdnsMessage, source: InetAddress, sourcePort: Int) {
        val current = synchronized(lock) { service }
        val theirs = mutableListOf<Pair<String, MutableList<MdnsRecord>>>()
        for (record in parsed.authorities) {
            val entry = theirs.firstOrNull { it.first == record.name }
            if (entry != null) {
                entry.second.add(record)
            } else {
                theirs.add(Pair(record.name, mutableListOf(record)))
            }
        }
        for (entry in theirs) {
            val name = entry.first
            val proposed = entry.second
            val ours = current.uniqueRecords(name)
            if (ours.isEmpty()) continue
            val probing = synchronized(lock) { phase == MDNS_STATE_PROBING }
            if (probing) {
                // Two hosts probing for the same name at the same moment:
                // the tiebreak decides. RFC 6762 §8.2 compares the data
                // with "its own tentative data", so this only applies
                // while we are still probing.
                //
                // Ours are lexicographically later: we win, and the other
                // host will defer. Ours are earlier: we defer — wait a
                // second, then probe again.
                if (Mdns.compareRecords(ours, proposed) < 0) {
                    loseTiebreak()
                }
                continue
            }
            // We own the name, so our data is no longer tentative and
            // the tiebreak does not apply: we defend it. RFC 6762 §8.1
            // says a host that is using a name should "generate its
            // response to defend that name immediately".
            defend(name, parsed, source, sourcePort)
        }
    }

    /**
     * Answers a probe for a name this responder owns.
     */
    private fun defend(name: String, parsed: MdnsMessage, source: InetAddress, sourcePort: Int) {
        val current = synchronized(lock) { service }
        val records = current.uniqueRecords(name)
        if (records.isEmpty()) return
        defenseCount.incrementAndGet()
        // RFC 6762 §8.1: the probes "SHOULD be sent as 'QU' questions
        // with the unicast-response bit set, to allow a defending host
        // to respond immediately via unicast, instead of potentially
        // having to wait before replying via multicast". A probe
        // without the bit is answered on the group (§6).
        val target = replyTarget(parsed, source, sourcePort)
        var answer = Mdns.unsolicited(records)
        // RFC 6762 §10.2: "The cache-flush bit MUST NOT be set in any
        // resource records in a response message sent in legacy unicast
        // responses to UDP ports other than 5353."
        if (target.port != Mdns.MULTICAST_PORT) {
            answer = Mdns.stripFlush(answer)
        }
        sendTo(answer, target)
    }

    /**
     * Deals with an answer from somebody else.
     */
    private fun handleResponse(parsed: MdnsMessage) {
        val current = synchronized(lock) { service }

        // The announcement hook comes first: a response is a peer saying
        // "I am here", whether or not it collides with our names.
        reportPeer(parsed, current)

        var conflicted = false
        for (name in listOf(current.instanceFullName(), current.host)) {
            val ours = current.uniqueRecords(name)
            if (ours.isEmpty()) continue
            for (record in parsed.answers + parsed.additionals) {
                if (record.ttl == 0L) {
                    // A goodbye: the other host is giving the record up,
                    // not claiming it.
                    continue
                }
                for (mine in ours) {
                    if (Mdns.conflicting(mine, record)) {
                        conflicted = true
                    }
                }
            }
        }
        if (!conflicted) return

        conflictCount.incrementAndGet()
        synchronized(lock) {
            if (phase == MDNS_STATE_PROBING) {
                // RFC 6762 §8.1: "During probing ... if any conflicting
                // Multicast DNS response is received, then the probing
                // host MUST defer to the existing host, and SHOULD choose
                // new names."
                outcome = true
            } else {
                // RFC 6762 §9: "MUST immediately reset its conflicted
                // unique record to probing state, and go through the
                // startup steps".
                phase = MDNS_STATE_PROBING
            }
        }
    }

    /**
     * Tells the onPeer hook about a peer this responder has heard.
     *
     * The responder's own announcement comes back to it on the group,
     * and so does its own answer to somebody else's question. Neither
     * is a peer: filing the host as its own peer would be nonsense.
     */
    private fun reportPeer(parsed: MdnsMessage, current: MdnsService) {
        val hook = options.onPeer ?: return
        val peer = peerFromResponse(parsed) ?: return
        // Our own announcement: the peer id is ours.
        if (peer.first == current.peerId) return
        // Our own announcement under a name we no longer own — we may
        // have renamed ourselves after losing a conflict.
        if (isOwnName(parsed, current)) return
        hook(peer.first, peer.second)
    }

    /**
     * The peer id and the address of a peer, out of a DNS-SD response.
     *
     * The peer id comes out of the TXT records, the port out of the
     * SRV record and the address out of the A record.
     */
    private fun peerFromResponse(parsed: MdnsMessage): Pair<String, String>? {
        var srv: MdnsRecord? = null
        var txt: MdnsRecord? = null
        for (record in parsed.answers + parsed.additionals) {
            when (record.rtype) {
                Mdns.TYPE_SRV -> if (srv == null) srv = record
                Mdns.TYPE_TXT -> if (txt == null) txt = record
            }
        }
        val server = srv ?: return null
        val text = txt ?: return null
        // The SRV and the TXT describe the same instance. If they do
        // not, the response carries more than one service, and pairing
        // them would be a guess.
        if (!server.name.equals(text.name, ignoreCase = true)) return null
        val peerId = Mdns.parseTxt(Mdns.decodeTxt(text.rdata), "peerId") ?: return null
        if (peerId.isEmpty()) return null
        if (server.rdata.size < 7) return null
        val port = server.rdata.u16(4)
        val target = try {
            Mdns.decodeName(server.rdata, 6).first
        } catch (e: MdnsException) {
            return null
        }
        val ip = addressFor(parsed, target) ?: return null
        return Pair(peerId, "$ip:$port")
    }

    /**
     * The address of a host name, out of the A records of a response.
     */
    private fun addressFor(parsed: MdnsMessage, target: String): String? {
        for (record in parsed.answers + parsed.additionals) {
            if (record.rtype != Mdns.TYPE_A || record.rdata.size != 4) continue
            if (!record.name.equals(target, ignoreCase = true)) continue
            return record.rdata.joinToString(".") { (it.toInt() and 0xFF).toString() }
        }
        return null
    }

    /**
     * Whether a response is about one of our own names.
     */
    private fun isOwnName(parsed: MdnsMessage, current: MdnsService): Boolean {
        val mine = listOf(current.instanceFullName(), current.host)
        for (record in parsed.answers + parsed.additionals) {
            for (name in mine) {
                if (record.name.equals(name, ignoreCase = true)) return true
            }
        }
        return false
    }

    /**
     * Where an answer goes.
     *
     * RFC 6762 §5.4: a question with the unicast-response bit set is
     * answered by unicast, straight back to the querier. A query from a
     * port other than 5353 is a legacy unicast query, and is answered
     * the same way. Everything else goes to the group, so that every
     * client on the link sees the answer.
     */
    private fun replyTarget(parsed: MdnsMessage, source: InetAddress, sourcePort: Int): InetSocketAddress {
        if (sourcePort != Mdns.MULTICAST_PORT) {
            return InetSocketAddress(source, sourcePort)
        }
        for (question in parsed.questions) {
            if (question.wantsUnicast()) {
                return InetSocketAddress(source, sourcePort)
            }
        }
        return InetSocketAddress(groupAddress(), Mdns.MULTICAST_PORT)
    }

    // ----- the startup sequence ----------------------------------------------

    /**
     * The startup sequence of RFC 6762 §8.
     */
    private fun progressLoop() {
        while (running.get()) {
            val current = synchronized(lock) { phase }
            when (current) {
                MDNS_STATE_PROBING -> {
                    if (runProbePhase()) {
                        // The name is taken. Take a new one and start over.
                        synchronized(lock) {
                            renameCount.incrementAndGet()
                            val n = renameCount.get() + 1
                            service = base.renamed(n)
                        }
                        continue
                    }
                    synchronized(lock) { phase = MDNS_STATE_ANNOUNCING }
                }
                MDNS_STATE_ANNOUNCING -> {
                    announce()
                    sleepMillis(options.announceInterval)
                    announce()
                    synchronized(lock) { phase = MDNS_STATE_ESTABLISHED }
                }
                MDNS_STATE_ESTABLISHED -> {
                    sleepMillis(50)
                }
                else -> return
            }
        }
    }

    /**
     * Probes for the names this responder wants.
     *
     * RFC 6762 §8.1: three queries, 250 ms apart, and the phase ends
     * 250 ms after the last one.
     *
     * It returns true when the name turned out to be taken.
     */
    private fun runProbePhase(): Boolean {
        while (running.get()) {
            synchronized(lock) { outcome = false }
            val pending = synchronized(lock) {
                val waiting = delay
                delay = 0
                waiting
            }
            val waitFor = if (pending > 0) {
                pending
            } else {
                // RFC 6762 §8.1: wait a random 0-250 ms before the first
                // probe, so that a pile of hosts waking together do not
                // all probe at the same instant.
                options.probeDelay ?: Math.floorMod(System.nanoTime() / 1_000_000, 250L)
            }
            sleepMillis(waitFor)

            val start = System.nanoTime()
            for (index in 0 until options.probeCount) {
                val due = start + options.probeInterval * index * 1_000_000
                val now = System.nanoTime()
                if (due > now) sleepMillis((due - now) / 1_000_000)
                if (!running.get()) return false
                sendProbes()
            }
            val due = start + options.probeInterval * options.probeCount * 1_000_000
            val now = System.nanoTime()
            if (due > now) sleepMillis((due - now) / 1_000_000)

            val taken: Boolean
            val standAside: Boolean
            synchronized(lock) {
                taken = outcome
                outcome = false
                standAside = deferred
                deferred = false
            }
            if (taken) return true
            if (standAside) {
                // Somebody else's records are lexicographically later.
                // RFC 6762 §8.2: wait a second and probe again.
                synchronized(lock) { delay = options.deferDelay }
                continue
            }
            return false
        }
        return false
    }

    /**
     * One probe query for each name this responder wants to own.
     */
    private fun sendProbes() {
        val current = synchronized(lock) { service }
        val group = InetSocketAddress(groupAddress(), Mdns.MULTICAST_PORT)
        val instance = current.instanceFullName()
        val records = current.uniqueRecords(instance)
        if (records.isNotEmpty()) {
            sendTo(Mdns.probeBytes(instance, records), group)
        }
        val hostRecords = current.uniqueRecords(current.host)
        if (hostRecords.isNotEmpty()) {
            sendTo(Mdns.probeBytes(current.host, hostRecords), group)
        }
        probeCount.addAndGet(2)
    }

    /**
     * The unsolicited announcement of §8.3.
     */
    private fun announce() {
        val current = synchronized(lock) { service }
        val packet = try {
            Mdns.announcementBytes(current)
        } catch (e: MdnsException) {
            ByteArray(0)
        }
        if (packet.isNotEmpty()) {
            sendTo(packet, InetSocketAddress(groupAddress(), Mdns.MULTICAST_PORT))
        }
        announcementCount.incrementAndGet()
    }

    /**
     * Gives the name up: somebody else's records are later.
     */
    private fun loseTiebreak() {
        synchronized(lock) {
            deferred = true
            if (phase != MDNS_STATE_PROBING) {
                phase = MDNS_STATE_PROBING
            }
        }
    }

    /**
     * Waits, unless the responder is closed.
     */
    private fun sleepMillis(millis: Long) {
        if (millis <= 0) return
        val end = System.nanoTime() + millis * 1_000_000
        while (running.get()) {
            val left = end - System.nanoTime()
            if (left <= 0) return
            try {
                Thread.sleep(minOf(20L, left / 1_000_000).coerceAtLeast(1L))
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                return
            }
        }
    }
}

/**
 * Binds a socket on the mDNS group, so a program can hear what the
 * responders on the link are saying.
 *
 * The socket shares the mDNS port with the responders and the
 * resolvers, and it joins the group. It is what a browser needs, and
 * what the tests use to hear an announcement.
 */
fun bindMdnsGroup(): MulticastSocket {
    val socket = MulticastSocket(null)
    socket.reuseAddress = true
    socket.bind(InetSocketAddress("0.0.0.0", Mdns.MULTICAST_PORT))
    socket.setOption(StandardSocketOptions.IP_MULTICAST_LOOP, true)
    socket.timeToLive = 255
    try {
        @Suppress("DEPRECATION")
        socket.joinGroup(InetAddress.getByName(Mdns.MULTICAST_GROUP))
    } catch (e: Exception) {
        // The host cannot multicast. The socket still receives the
        // unicast traffic that arrives at the mDNS port.
    }
    return socket
}

/** Raised when a DNS-SD packet cannot be read or written. */
class MdnsException(message: String) : Exception(message)

// ----- the byte helpers -----------------------------------------------------

/** A big-endian byte buffer. */
internal class Bytes {
    private val out = ByteArrayOutputStream()

    /** Writes one byte. */
    fun byte(value: Int) {
        out.write(value and 0xFF)
    }

    /** Writes a 16-bit number, big-endian. */
    fun u16(value: Int) {
        out.write((value shr 8) and 0xFF)
        out.write(value and 0xFF)
    }

    /** Writes a 32-bit number, big-endian. */
    fun u32(value: Long) {
        out.write(((value shr 24) and 0xFF).toInt())
        out.write(((value shr 16) and 0xFF).toInt())
        out.write(((value shr 8) and 0xFF).toInt())
        out.write((value and 0xFF).toInt())
    }

    /** Writes bytes as they are. */
    fun raw(bytes: ByteArray) {
        out.write(bytes, 0, bytes.size)
    }

    /** The bytes written so far. */
    fun bytes(): ByteArray = out.toByteArray()
}

/** The 16-bit number at an offset, read as unsigned. */
internal fun ByteArray.u16(offset: Int): Int =
    ((this[offset].toInt() and 0xFF) shl 8) or (this[offset + 1].toInt() and 0xFF)

/** The 32-bit number at an offset, read as unsigned. */
internal fun ByteArray.u32(offset: Int): Long =
    ((this[offset].toLong() and 0xFF) shl 24) or
        ((this[offset + 1].toLong() and 0xFF) shl 16) or
        ((this[offset + 2].toLong() and 0xFF) shl 8) or
        (this[offset + 3].toLong() and 0xFF)
