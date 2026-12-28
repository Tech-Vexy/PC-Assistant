package netmesh

import java.math.BigDecimal
import java.math.RoundingMode

/**
 * A small JSON model.
 *
 * NetMesh needs two things from JSON: a *wire* form (the bytes that
 * go into a frame) and a *canonical* form (the bytes that get
 * signed). The canonical form is defined in SPEC §5.4 and is
 * byte-for-byte identical across all five SDKs — the Go's
 * `pkg/identity/canonical.go` is the reference.
 *
 * The model keeps numbers as their literal text so an integer never
 * picks up a decimal point on the way through.
 */
sealed class Json {
    object Null : Json()

    data class Bool(val value: Boolean) : Json()

    /** A number, held as its literal text. */
    data class Num(val text: String) : Json()

    data class Str(val value: String) : Json()

    data class Arr(val items: List<Json>) : Json()

    data class Obj(val fields: Map<String, Json>) : Json()

    companion object {
        fun str(value: String): Json = Str(value)
        fun bool(value: Boolean): Json = Bool(value)
        fun num(value: Int): Json = Num(value.toString())
        fun num(value: Long): Json = Num(value.toString())
        fun num(value: Double): Json = Num(Canonical.canonicalNumber(value))
        fun obj(vararg pairs: Pair<String, Json>): Json.Obj = Obj(linkedMapOf(*pairs))
        fun arr(items: List<Json>): Json.Arr = Arr(items)
        fun arr(vararg items: Json): Json = Arr(items.toList())
        fun arrOfStrings(items: Collection<String>): Json = Arr(items.map { Str(it) })
    }
}

/** The string value of this node, or null if it is not a string. */
val Json.stringValue: String?
    get() = (this as? Json.Str)?.value

/** The object node, or null if this is not an object. */
val Json.objectValue: Json.Obj?
    get() = this as? Json.Obj

/** The array items of this node, or null if it is not an array. */
val Json.arrayValue: List<Json>?
    get() = (this as? Json.Arr)?.items

/** The named child of an object node, or null. */
fun Json.obj(vararg path: String): Json? {
    var node: Json = this
    for (key in path) {
        node = node.objectValue?.fields?.get(key) ?: return null
    }
    return node
}

/** The named child of an object node as a string, or null. */
fun Json.str(vararg path: String): String? = obj(*path)?.stringValue

/** The named child of an object node as a list of strings, or null. */
fun Json.strings(vararg path: String): List<String>? =
    obj(*path)?.arrayValue?.map { it.stringValue ?: "" }

/**
 * The canonical JSON form — SPEC §5.4.
 *
 * The rules, which every SDK must implement identically:
 *   - object keys sorted by codepoint
 *   - numbers as a decimal with no exponent, at most 18 fractional
 *     digits, with the trailing zeros removed
 *   - arrays in order
 *   - no whitespace
 *   - no HTML escaping (`<`, `>`, `&` are literal)
 */
object Canonical {

    /**
     * A number in the canonical decimal form.
     *
     * The reference implementation uses Go's `big.Float` with 18
     * fractional digits and strips the trailing zeros. The exact
     * binary value of the double is what gets rounded — so 0.1 is
     * `0.100000000000000006`, not `0.1`.
     */
    fun canonicalNumber(value: Double): String {
        if (value.isNaN()) return "null"
        if (value.isInfinite()) return if (value > 0) "Infinity" else "-Infinity"
        val decimal = BigDecimal(value).setScale(18, RoundingMode.HALF_EVEN)
        var text = decimal.toPlainString()
        if (text.contains('.')) {
            text = text.trimEnd('0').trimEnd('.')
            if (text.isEmpty() || text == "-") text = "0"
        }
        return text
    }

    /** The canonical bytes of a JSON tree. */
    fun bytes(value: Json): ByteArray = write(value).toByteArray(Charsets.UTF_8)

    /** The canonical text of a JSON tree. */
    fun write(value: Json): String {
        val out = StringBuilder()
        writeInto(value, out)
        return out.toString()
    }

    private fun writeInto(value: Json, out: StringBuilder) {
        when (value) {
            is Json.Null -> out.append("null")
            is Json.Bool -> out.append(if (value.value) "true" else "false")
            is Json.Num -> out.append(value.text)
            is Json.Str -> escape(value.value, out)
            is Json.Arr -> {
                out.append('[')
                value.items.forEachIndexed { index, item ->
                    if (index > 0) out.append(',')
                    writeInto(item, out)
                }
                out.append(']')
            }
            is Json.Obj -> {
                out.append('{')
                // Sorted by codepoint. Kotlin's String.compareTo compares
                // UTF-16 code units, which is the same order for the
                // ASCII keys the protocol uses.
                value.fields.keys.sorted().forEachIndexed { index, key ->
                    if (index > 0) out.append(',')
                    escape(key, out)
                    out.append(':')
                    writeInto(value.fields.getValue(key), out)
                }
                out.append('}')
            }
        }
    }

    /**
     * Escapes a string the way Go's `encoding/json` does with
     * `SetEscapeHTML(false)`.
     *
     * The HTML characters are literal, the control characters are
     * escaped, and U+2028/U+2029 are escaped because they are line
     * terminators in JavaScript.
     */
    private fun escape(value: String, out: StringBuilder) {
        out.append('"')
        for (ch in value) {
            when {
                ch == '"' -> out.append("\\\"")
                ch == '\\' -> out.append("\\\\")
                ch == '\n' -> out.append("\\n")
                ch == '\r' -> out.append("\\r")
                ch == '\t' -> out.append("\\t")
                ch == '\b' -> out.append("\\b")
                ch == '\u000C' -> out.append("\\f")
                ch < ' ' -> out.append(String.format("\\u%04x", ch.code))
                ch == '\u2028' -> out.append("\\u2028")
                ch == '\u2029' -> out.append("\\u2029")
                else -> out.append(ch)
            }
        }
        out.append('"')
    }
}

/**
 * A JSON parser.
 *
 * It exists so the SDK has no dependency at all — the JDK has no
 * JSON parser, and pulling one in would break the "one jar, no
 * dependencies" promise the mobile target needs.
 *
 * Numbers go through the canonical form, exactly like the Go's
 * `json.Unmarshal` into an `any` followed by `MarshalCanonical`:
 * every parsed number is a float64 on the Go's side, so every parsed
 * number is a double here too.
 */
object JsonParser {

    /** Parses a complete JSON document. */
    fun parse(text: String): Json {
        val parser = Cursor(text)
        val value = parser.readValue()
        parser.skipWhitespace()
        if (!parser.atEnd()) throw JsonException("trailing data at offset ${parser.offset}")
        return value
    }

    /** Parses a complete JSON document from bytes. */
    fun parse(bytes: ByteArray): Json = parse(String(bytes, Charsets.UTF_8))

    private class Cursor(private val text: String) {
        var offset = 0

        fun atEnd(): Boolean = offset >= text.length

        fun skipWhitespace() {
            while (offset < text.length) {
                when (text[offset]) {
                    ' ', '\t', '\n', '\r' -> offset++
                    else -> return
                }
            }
        }

        fun readValue(): Json {
            skipWhitespace()
            if (atEnd()) throw JsonException("unexpected end of input")
            return when (val ch = text[offset]) {
                '{' -> readObject()
                '[' -> readArray()
                '"' -> Json.Str(readString())
                't' -> readLiteral("true", Json.Bool(true))
                'f' -> readLiteral("false", Json.Bool(false))
                'n' -> readLiteral("null", Json.Null)
                else -> if (ch == '-' || ch.isDigit()) readNumber()
                else throw JsonException("unexpected character '$ch' at offset $offset")
            }
        }

        private fun readLiteral(literal: String, value: Json): Json {
            if (!text.startsWith(literal, offset)) {
                throw JsonException("invalid literal at offset $offset")
            }
            offset += literal.length
            return value
        }

        private fun readObject(): Json {
            offset++ // '{'
            val fields = LinkedHashMap<String, Json>()
            skipWhitespace()
            if (!atEnd() && text[offset] == '}') {
                offset++
                return Json.Obj(fields)
            }
            while (true) {
                skipWhitespace()
                if (atEnd() || text[offset] != '"') {
                    throw JsonException("expected a key at offset $offset")
                }
                val key = readString()
                skipWhitespace()
                if (atEnd() || text[offset] != ':') {
                    throw JsonException("expected ':' at offset $offset")
                }
                offset++
                fields[key] = readValue()
                skipWhitespace()
                if (atEnd()) throw JsonException("unterminated object")
                when (text[offset]) {
                    ',' -> offset++
                    '}' -> {
                        offset++
                        return Json.Obj(fields)
                    }
                    else -> throw JsonException("expected ',' or '}' at offset $offset")
                }
            }
        }

        private fun readArray(): Json {
            offset++ // '['
            val items = mutableListOf<Json>()
            skipWhitespace()
            if (!atEnd() && text[offset] == ']') {
                offset++
                return Json.Arr(items)
            }
            while (true) {
                items.add(readValue())
                skipWhitespace()
                if (atEnd()) throw JsonException("unterminated array")
                when (text[offset]) {
                    ',' -> offset++
                    ']' -> {
                        offset++
                        return Json.Arr(items)
                    }
                    else -> throw JsonException("expected ',' or ']' at offset $offset")
                }
            }
        }

        private fun readString(): String {
            offset++ // the opening quote
            val out = StringBuilder()
            while (true) {
                if (atEnd()) throw JsonException("unterminated string")
                when (val ch = text[offset]) {
                    '"' -> {
                        offset++
                        return out.toString()
                    }
                    '\\' -> {
                        offset++
                        if (atEnd()) throw JsonException("unterminated escape")
                        when (val esc = text[offset]) {
                            '"' -> out.append('"')
                            '\\' -> out.append('\\')
                            '/' -> out.append('/')
                            'b' -> out.append('\b')
                            'f' -> out.append('\u000C')
                            'n' -> out.append('\n')
                            'r' -> out.append('\r')
                            't' -> out.append('\t')
                            'u' -> {
                                if (offset + 4 >= text.length) {
                                    throw JsonException("truncated \\u escape")
                                }
                                val hex = text.substring(offset + 1, offset + 5)
                                offset += 4
                                out.append(
                                    hex.toInt(16).toChar()
                                )
                            }
                            else -> throw JsonException("invalid escape '\\$esc'")
                        }
                        offset++
                    }
                    else -> {
                        out.append(ch)
                        offset++
                    }
                }
            }
        }

        private fun readNumber(): Json {
            val start = offset
            if (!atEnd() && text[offset] == '-') offset++
            while (!atEnd() && text[offset].isDigit()) offset++
            if (!atEnd() && text[offset] == '.') {
                offset++
                while (!atEnd() && text[offset].isDigit()) offset++
            }
            if (!atEnd() && (text[offset] == 'e' || text[offset] == 'E')) {
                offset++
                if (!atEnd() && (text[offset] == '+' || text[offset] == '-')) offset++
                while (!atEnd() && text[offset].isDigit()) offset++
            }
            val literal = text.substring(start, offset)
            val value = literal.toDoubleOrNull()
                ?: throw JsonException("invalid number '$literal'")
            return Json.Num(Canonical.canonicalNumber(value))
        }
    }
}

/** Raised when a JSON document cannot be parsed. */
class JsonException(message: String) : Exception(message)

/**
 * The plain (non-canonical) JSON writer.
 *
 * The wire form does not have to be canonical — the receiver parses
 * it, and the signature is always over the canonical bytes. But it
 * has to be *stable*, so the same tree always produces the same
 * bytes.
 */
object JsonWriter {

    /** Writes a JSON tree to compact text. */
    fun write(value: Json): String {
        val out = StringBuilder()
        writeInto(value, out)
        return out.toString()
    }

    /** Writes a JSON tree to compact UTF-8 bytes. */
    fun bytes(value: Json): ByteArray = write(value).toByteArray(Charsets.UTF_8)

    private fun writeInto(value: Json, out: StringBuilder) {
        when (value) {
            is Json.Null -> out.append("null")
            is Json.Bool -> out.append(if (value.value) "true" else "false")
            is Json.Num -> out.append(value.text)
            is Json.Str -> writeString(value.value, out)
            is Json.Arr -> {
                out.append('[')
                value.items.forEachIndexed { index, item ->
                    if (index > 0) out.append(',')
                    writeInto(item, out)
                }
                out.append(']')
            }
            is Json.Obj -> {
                out.append('{')
                value.fields.entries.forEachIndexed { index, entry ->
                    if (index > 0) out.append(',')
                    writeString(entry.key, out)
                    out.append(':')
                    writeInto(entry.value, out)
                }
                out.append('}')
            }
        }
    }

    private fun writeString(value: String, out: StringBuilder) {
        out.append('"')
        for (ch in value) {
            when {
                ch == '"' -> out.append("\\\"")
                ch == '\\' -> out.append("\\\\")
                ch == '\n' -> out.append("\\n")
                ch == '\r' -> out.append("\\r")
                ch == '\t' -> out.append("\\t")
                ch == '\b' -> out.append("\\b")
                ch == '\u000C' -> out.append("\\f")
                ch < ' ' -> out.append(String.format("\\u%04x", ch.code))
                else -> out.append(ch)
            }
        }
        out.append('"')
    }
}
