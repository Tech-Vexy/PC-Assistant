package netmesh

import java.math.BigInteger
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.PublicKey
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.NamedParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import java.security.spec.XECPrivateKeySpec
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/** SHA-256 of the bytes. */
fun sha256(data: ByteArray): ByteArray =
    MessageDigest.getInstance("SHA-256").digest(data)

/** The hex encoding of the bytes. */
fun ByteArray.hex(): String = joinToString("") { "%02x".format(it) }

/** The bytes of a hex string, or null if it is not valid hex. */
fun String.unhex(): ByteArray? {
    if (length % 2 != 0) return null
    val out = ByteArray(length / 2)
    for (i in out.indices) {
        val hi = Character.digit(this[i * 2], 16)
        val lo = Character.digit(this[i * 2 + 1], 16)
        if (hi < 0 || lo < 0) return null
        out[i] = ((hi shl 4) or lo).toByte()
    }
    return out
}

/** The base64 encoding of the bytes. */
fun ByteArray.base64(): String = java.util.Base64.getEncoder().encodeToString(this)

/** The bytes of a base64 string. */
fun String.unbase64(): ByteArray = java.util.Base64.getDecoder().decode(this)

/**
 * HKDF-SHA256 (RFC 5869).
 *
 * The session key derivation depends on it, so it is written out
 * here rather than pulled in — the SDK has no dependencies, and the
 * JDK's `Mac` is the only thing it needs.
 */
object Hkdf {

    /** The extract step: PRK = HMAC(salt, ikm). */
    fun extract(salt: ByteArray, ikm: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(if (salt.isEmpty()) ByteArray(32) else salt, "HmacSHA256"))
        return mac.doFinal(ikm)
    }

    /** The expand step: okm of the requested length. */
    fun expand(prk: ByteArray, info: ByteArray, length: Int): ByteArray {
        val out = ByteArray(length)
        var previous = ByteArray(0)
        var offset = 0
        var counter = 1
        while (offset < length) {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(prk, "HmacSHA256"))
            mac.update(previous)
            mac.update(info)
            mac.update(counter.toByte())
            previous = mac.doFinal()
            val take = minOf(previous.size, length - offset)
            System.arraycopy(previous, 0, out, offset, take)
            offset += take
            counter++
        }
        return out
    }

    /** The full extract-and-expand. */
    fun derive(salt: ByteArray, ikm: ByteArray, info: ByteArray, length: Int): ByteArray =
        expand(extract(salt, ikm), info, length)
}

/**
 * The XChaCha20-Poly1305 AEAD.
 *
 * The JVM has ChaCha20-Poly1305 (RFC 8439) but not the X variant,
 * so the X step is done here: HChaCha20 derives a subkey from the
 * first 16 bytes of the 24-byte nonce, and the AEAD then runs with
 * a 12-byte nonce made of four zero bytes and the nonce's last
 * eight bytes.
 *
 * That is exactly what the Rust SDK does with the same trick, and
 * the shared vectors pin the result byte for byte.
 */
object XChaCha20Poly1305 {

    /** The nonce length, in bytes. */
    const val NONCE_LENGTH = 24

    /** The key length, in bytes. */
    const val KEY_LENGTH = 32

    /**
     * Encrypts and appends the Poly1305 tag.
     *
     * The caller must not reuse a (key, nonce) pair.
     */
    fun seal(key: ByteArray, nonce: ByteArray, plaintext: ByteArray, aad: ByteArray): ByteArray {
        require(key.size == KEY_LENGTH) { "the key must be $KEY_LENGTH bytes" }
        require(nonce.size == NONCE_LENGTH) { "the nonce must be $NONCE_LENGTH bytes" }
        val cipher = Cipher.getInstance("ChaCha20-Poly1305")
        cipher.init(
            Cipher.ENCRYPT_MODE,
            SecretKeySpec(HChaCha20.deriveSubkey(key, nonce), "ChaCha20"),
            IvParameterSpec(innerNonce(nonce))
        )
        cipher.updateAAD(aad)
        return cipher.doFinal(plaintext)
    }

    /**
     * Decrypts and checks the Poly1305 tag.
     *
     * It throws if the ciphertext was altered, if the aad differs,
     * or if the key is wrong.
     */
    fun open(key: ByteArray, nonce: ByteArray, ciphertext: ByteArray, aad: ByteArray): ByteArray {
        require(key.size == KEY_LENGTH) { "the key must be $KEY_LENGTH bytes" }
        require(nonce.size == NONCE_LENGTH) { "the nonce must be $NONCE_LENGTH bytes" }
        val cipher = Cipher.getInstance("ChaCha20-Poly1305")
        cipher.init(
            Cipher.DECRYPT_MODE,
            SecretKeySpec(HChaCha20.deriveSubkey(key, nonce), "ChaCha20"),
            IvParameterSpec(innerNonce(nonce))
        )
        cipher.updateAAD(aad)
        return cipher.doFinal(ciphertext)
    }

    /** The 12-byte nonce the IETF AEAD runs with. */
    private fun innerNonce(nonce: ByteArray): ByteArray =
        ByteArray(12).also { System.arraycopy(nonce, 16, it, 4, 8) }
}

/**
 * HChaCha20 — the key derivation that makes XChaCha20 X.
 *
 * It is the ChaCha20 block function with a zero counter, keyed with
 * the session key and the first 16 bytes of the nonce, keeping
 * words 0-3 and 12-15 of the final state.
 */
object HChaCha20 {

    private val CONSTANTS = intArrayOf(0x61707865, 0x3320646e, 0x79622d32, 0x6b206574)

    /** Derives the 32-byte subkey. */
    fun deriveSubkey(key: ByteArray, nonce24: ByteArray): ByteArray {
        require(key.size == 32) { "the key must be 32 bytes" }
        require(nonce24.size >= 16) { "the nonce must be at least 16 bytes" }
        val state = IntArray(16)
        System.arraycopy(CONSTANTS, 0, state, 0, 4)
        for (i in 0 until 8) {
            state[4 + i] = littleEndianInt(key, i * 4)
        }
        for (i in 0 until 4) {
            state[12 + i] = littleEndianInt(nonce24, i * 4)
        }
        val working = state.copyOf()
        for (round in 0 until 10) {
            quarterRound(working, 0, 4, 8, 12)
            quarterRound(working, 1, 5, 9, 13)
            quarterRound(working, 2, 6, 10, 14)
            quarterRound(working, 3, 7, 11, 15)
            quarterRound(working, 0, 5, 10, 15)
            quarterRound(working, 1, 6, 11, 12)
            quarterRound(working, 2, 7, 8, 13)
            quarterRound(working, 3, 4, 9, 14)
        }
        val out = ByteArray(32)
        for (i in 0 until 4) {
            putLittleEndian(out, i * 4, working[i])
        }
        for (i in 0 until 4) {
            putLittleEndian(out, 16 + i * 4, working[12 + i])
        }
        return out
    }

    private fun quarterRound(s: IntArray, a: Int, b: Int, c: Int, d: Int) {
        // A rotate left by n is (x shl n) or (x ushr (32 - n)) — the
        // right shift has to be by the *complement*, or the two halves
        // overlap and the result is not a rotation at all.
        s[a] += s[b]; s[d] = s[d] xor s[a]; s[d] = s[d] shl 16 or (s[d] ushr 16)
        s[c] += s[d]; s[b] = s[b] xor s[c]; s[b] = s[b] shl 12 or (s[b] ushr 20)
        s[a] += s[b]; s[d] = s[d] xor s[a]; s[d] = s[d] shl 8 or (s[d] ushr 24)
        s[c] += s[d]; s[b] = s[b] xor s[c]; s[b] = s[b] shl 7 or (s[b] ushr 25)
    }

    private fun littleEndianInt(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xff) or
            ((bytes[offset + 1].toInt() and 0xff) shl 8) or
            ((bytes[offset + 2].toInt() and 0xff) shl 16) or
            ((bytes[offset + 3].toInt() and 0xff) shl 24)

    private fun putLittleEndian(out: ByteArray, offset: Int, value: Int) {
        out[offset] = (value and 0xff).toByte()
        out[offset + 1] = ((value ushr 8) and 0xff).toByte()
        out[offset + 2] = ((value ushr 16) and 0xff).toByte()
        out[offset + 3] = ((value ushr 24) and 0xff).toByte()
    }
}

/**
 * The Ed25519 public key derivation.
 *
 * The JDK can sign with Ed25519 but it cannot derive the public key
 * from a private key — the `EdECPrivateKey` interface exposes only
 * the seed. The shared cross-SDK vectors need a *fixed* keypair, so
 * the derivation has to happen somewhere.
 *
 * It is written out here, on the curve25519 Edwards form, because
 * that keeps the SDK dependency-free. The test suite checks it
 * against the JDK's own key generation, so a mistake here cannot
 * pass unnoticed.
 */
object Ed25519Derivation {

    private val P: BigInteger = BigInteger.TWO.pow(255).subtract(BigInteger.valueOf(19))
    private val D: BigInteger = BigInteger.valueOf(-121665)
        .multiply(BigInteger.valueOf(121666).modInverse(P))
        .mod(P)
    /** The 2d constant the point addition needs: C = T1 * 2d * T2. */
    private val D2: BigInteger = D.multiply(BigInteger.TWO).mod(P)
    private val SQRT_M1: BigInteger = BigInteger.TWO
        .modPow(P.subtract(BigInteger.ONE).divide(BigInteger.valueOf(4)), P)

    /** The base point's y coordinate: 4/5. */
    private val BY: BigInteger = BigInteger.valueOf(4)
        .multiply(BigInteger.valueOf(5).modInverse(P))
        .mod(P)

    private val BASE: Point = Point(
        x = recoverX(BY, false),
        y = BY,
        z = BigInteger.ONE,
        t = BigInteger.ZERO
    ).also { it.t = it.x.multiply(it.y).mod(P) }

    private class Point(val x: BigInteger, val y: BigInteger, val z: BigInteger, var t: BigInteger)

    /** The 32-byte public key for a 32-byte Ed25519 seed. */
    fun publicKeyFromSeed(seed: ByteArray): ByteArray {
        require(seed.size == 32) { "the seed must be 32 bytes" }
        val digest = MessageDigest.getInstance("SHA-512").digest(seed)
        val scalarBytes = digest.copyOf(32)
        scalarBytes[0] = (scalarBytes[0].toInt() and 248).toByte()
        scalarBytes[31] = (scalarBytes[31].toInt() and 127).toByte()
        scalarBytes[31] = (scalarBytes[31].toInt() or 64).toByte()
        val scalar = BigInteger(1, scalarBytes.reversedArray())
        val point = scalarMultiply(BASE, scalar)
        val y = point.y.multiply(point.z.modInverse(P)).mod(P)
        val x = point.x.multiply(point.z.modInverse(P)).mod(P)
        // The compressed encoding is y as a 32-byte little-endian
        // integer. BigInteger's two's complement may carry a leading
        // zero byte, so the bytes are taken from the end.
        val raw = y.toByteArray()
        val encoded = ByteArray(32)
        for (i in 0 until 32) {
            val index = raw.size - 1 - i
            encoded[i] = if (index >= 0) raw[index] else 0
        }
        if (x.testBit(0)) {
            encoded[31] = (encoded[31].toInt() or 0x80).toByte()
        }
        return encoded
    }

    private fun scalarMultiply(point: Point, scalar: BigInteger): Point {
        var result = Point(BigInteger.ZERO, BigInteger.ONE, BigInteger.ONE, BigInteger.ZERO)
        var addend = point
        var bits = scalar
        while (bits.signum() > 0) {
            if (bits.testBit(0)) result = add(result, addend)
            addend = doublePoint(addend)
            bits = bits.shiftRight(1)
        }
        return result
    }

    private fun add(p: Point, q: Point): Point {
        val a = p.y.subtract(p.x).multiply(q.y.subtract(q.x)).mod(P)
        val b = p.y.add(p.x).multiply(q.y.add(q.x)).mod(P)
        val c = p.t.multiply(D2).multiply(q.t).mod(P)
        val d = p.z.multiply(BigInteger.TWO).multiply(q.z).mod(P)
        val e = b.subtract(a).mod(P)
        val f = d.subtract(c).mod(P)
        val g = d.add(c).mod(P)
        val h = b.add(a).mod(P)
        return Point(e.multiply(f).mod(P), g.multiply(h).mod(P), f.multiply(g).mod(P), e.multiply(h).mod(P))
    }

    private fun doublePoint(p: Point): Point {
        val a = p.x.multiply(p.x).mod(P)
        val b = p.y.multiply(p.y).mod(P)
        val c = p.z.multiply(p.z).multiply(BigInteger.TWO).mod(P)
        val d = a.negate().mod(P)
        val e = p.x.add(p.y).mod(P).let { it.multiply(it).mod(P) }.subtract(a).subtract(b).mod(P)
        val g = d.add(b).mod(P)
        val f = g.subtract(c).mod(P)
        val h = d.subtract(b).mod(P)
        return Point(e.multiply(f).mod(P), g.multiply(h).mod(P), f.multiply(g).mod(P), e.multiply(h).mod(P))
    }

    private fun recoverX(y: BigInteger, odd: Boolean): BigInteger {
        val y2 = y.multiply(y).mod(P)
        val u = y2.subtract(BigInteger.ONE).mod(P)
        val v = D.multiply(y2).add(BigInteger.ONE).mod(P)
        // For p = 5 (mod 8) the candidate square root is a^((p+3)/8);
        // (p+1)/4 is the exponent for p = 3 (mod 4) and lands on a
        // non-root here.
        var x = u.multiply(v.modInverse(P)).mod(P)
            .modPow(P.add(BigInteger.valueOf(3)).divide(BigInteger.valueOf(8)), P)
        if (x.multiply(x).subtract(u.multiply(v.modInverse(P))).mod(P).signum() != 0) {
            x = x.multiply(SQRT_M1).mod(P)
        }
        if (x.testBit(0) != odd) {
            x = P.subtract(x)
        }
        return x
    }
}

/**
 * An Ed25519 keypair.
 *
 * The JDK does the signing; the public key is derived here when the
 * keypair comes from a seed.
 */
class KeyPair private constructor(
    private val key: Any,
    /** The 32-byte raw public key. */
    val publicKey: ByteArray,
    private val seed: ByteArray?
) {

    /** The hex-encoded public key — the peer id. */
    val peerId: String get() = publicKey.hex()

    /** The raw Ed25519 seed, or null for a keypair that was not built from one. */
    val seedBytes: ByteArray? get() = seed

    /** Signs the message with Ed25519. */
    fun sign(message: ByteArray): ByteArray {
        val privateKey = key as? PrivateKey
            ?: throw IllegalStateException("this keypair is verify-only: it has no private half")
        val signer = Signature.getInstance("Ed25519")
        signer.initSign(privateKey)
        signer.update(message)
        return signer.sign()
    }

    /** The PKCS#8 encoding of the private key. */
    fun encodedPrivateKey(): ByteArray = (key as? PrivateKey)?.encoded
        ?: throw IllegalStateException("this keypair is verify-only: it has no private half")

    /** A verify-only keypair for the given public key. */
    companion object {

        private val RANDOM = SecureRandom()

        /** Generates a fresh keypair. */
        fun generate(): KeyPair {
            val pair = KeyPairGeneratorEd25519.generate()
            return KeyPair(pair.private, rawPublicKey(pair.public), null)
        }

        /** The 32 raw bytes of an Ed25519 public key. */
        fun rawPublicKey(key: PublicKey): ByteArray {
            val encoded = key.encoded
            return encoded.copyOfRange(encoded.size - 32, encoded.size)
        }

        /** Builds a keypair from a 32-byte Ed25519 seed. */
        fun fromSeed(seed: ByteArray): KeyPair {
            require(seed.size == 32) { "the seed must be 32 bytes" }
            val publicKey = Ed25519Derivation.publicKeyFromSeed(seed)
            val privateKey = privateKeyFromSeed(seed)
            return KeyPair(privateKey, publicKey, seed.copyOf())
        }

        /** Builds a verify-only keypair from a public key. */
        fun fromPublicKey(publicKey: ByteArray): KeyPair {
            require(publicKey.size == 32) { "the public key must be 32 bytes" }
            return KeyPair(ed25519PublicKey(publicKey), publicKey.copyOf(), null)
        }

        /** Builds a keypair from a PKCS#8-encoded private key. */
        fun fromEncodedPrivateKey(encoded: ByteArray): KeyPair {
            val key = KeyFactory.getInstance("Ed25519").generatePrivate(PKCS8EncodedKeySpec(encoded))
            val seed = seedFromEncoded(encoded)
            val publicKey = if (seed != null) {
                Ed25519Derivation.publicKeyFromSeed(seed)
            } else {
                ByteArray(0)
            }
            return KeyPair(key, publicKey, seed)
        }

        /** The 32-byte seed inside a PKCS#8 Ed25519 private key. */
        fun seedFromEncoded(encoded: ByteArray): ByteArray? {
            // PKCS#8: 30 <len> 02 01 00 30 05 06 03 2b 65 70 04 22 04 20 <32-byte seed>
            if (encoded.size < 32) return null
            val candidate = encoded.copyOfRange(encoded.size - 32, encoded.size)
            return candidate
        }

        private fun privateKeyFromSeed(seed: ByteArray): PrivateKey {
            // The PKCS#8 wrapper for an Ed25519 private key is fixed
            // except for the seed itself.
            val prefix = byteArrayOf(
                0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
                0x04, 0x22, 0x04, 0x20
            )
            return KeyFactory.getInstance("Ed25519")
                .generatePrivate(PKCS8EncodedKeySpec(prefix + seed))
        }
    }
}

/**
 * The JDK's public key object for a raw Ed25519 public key.
 *
 * The raw 32 bytes are the compressed point; the X.509
 * SubjectPublicKeyInfo wrapper (RFC 8410) is the header the JDK
 * wants. Building the key through `EdECPoint` instead does not
 * verify the JDK's own signatures, so the wrapper is the way.
 */
private fun ed25519PublicKey(publicKey: ByteArray): PublicKey {
    val prefix = byteArrayOf(
        0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00
    )
    return KeyFactory.getInstance("Ed25519")
        .generatePublic(X509EncodedKeySpec(prefix + publicKey))
}

/** Verifies an Ed25519 signature with a raw public key. */
fun verifyEd25519(publicKey: ByteArray, message: ByteArray, signature: ByteArray): Boolean = try {
    val verifier = Signature.getInstance("Ed25519")
    verifier.initVerify(ed25519PublicKey(publicKey))
    verifier.update(message)
    verifier.verify(signature)
} catch (e: Exception) {
    false
}

/** The X25519 shared secret for a raw private key and a raw public key. */
fun x25519SharedSecret(privateKey: ByteArray, publicKey: ByteArray): ByteArray {
    val agreement = KeyAgreement.getInstance("X25519")
    val key = KeyFactory.getInstance("XDH")
        .generatePrivate(XECPrivateKeySpec(NamedParameterSpec.X25519, privateKey))
    agreement.init(key)
    agreement.doPhase(
        KeyFactory.getInstance("XDH")
            .generatePublic(X509EncodedKeySpec(x25519Spki(publicKey))),
        true
    )
    return agreement.generateSecret()
}

/** A fresh X25519 keypair, as raw private and public bytes. */
fun x25519Generate(): Pair<ByteArray, ByteArray> {
    val pair = KeyPairGeneratorEd25519.x25519()
    val privateKey = pair.private.encoded
    // The X.509 encoding of an X25519 public key is a fixed prefix
    // plus the 32 raw bytes.
    val encoded = pair.public.encoded
    val raw = encoded.copyOfRange(encoded.size - 32, encoded.size)
    return privateKey.copyOfRange(privateKey.size - 32, privateKey.size) to raw
}

/** The X.509 SubjectPublicKeyInfo wrapper for an X25519 public key. */
private fun x25519Spki(raw: ByteArray): ByteArray {
    val prefix = byteArrayOf(
        0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x03, 0x21, 0x00
    )
    return prefix + raw
}

/**
 * The JDK's Ed25519 and X25519 key generators.
 *
 * They are wrapped here so the rest of the SDK does not have to know
 * which `KeyPairGenerator` provider is in play.
 */
internal object KeyPairGeneratorEd25519 {
    fun generate(): java.security.KeyPair = java.security.KeyPairGenerator.getInstance("Ed25519").generateKeyPair()

    fun x25519(): java.security.KeyPair = java.security.KeyPairGenerator.getInstance("X25519").generateKeyPair()
}
