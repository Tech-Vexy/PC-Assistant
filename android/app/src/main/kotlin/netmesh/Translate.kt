package netmesh

/**
 * The message-level translation between the framework profiles.
 *
 * NetMesh carries envelopes for many frameworks over the same wire.
 * If an OpenAI-style agent talks to an Anthropic-style agent, the
 * two have to agree on the *semantic* shape of their messages even
 * though their JSON shapes differ.
 *
 * The rules the shared translation vectors pin:
 *   - an empty optional field is **omitted**, not null and not empty
 *   - a required array is always an array, never null
 *   - a tool result's content is the *string*, unquoted
 *   - a tool call's arguments are the canonical JSON — sorted keys,
 *     no whitespace — because they travel as a string inside the
 *     message and nothing else normalises them
 *   - an unknown role is refused, and the message names the role
 */
object Translate {

    /**
     * Converts one OpenAI ChatMessage to the Anthropic shape.
     *
     *   - role=system / role=developer / role=user all become
     *     Anthropic role=user
     *   - role=assistant stays assistant, and its tool_calls become
     *     tool_use content blocks
     *   - role=tool becomes a tool_result content block
     */
    fun openAIToAnthropicMessage(input: Json.Obj): Json.Obj {
        val role = input.str("role") ?: ""
        val content = input.str("content") ?: ""
        val blocks = mutableListOf<Json>()
        var outRole = role
        when (role) {
            "system", "developer" -> {
                outRole = "user"
                if (content.isNotEmpty()) {
                    blocks.add(Json.obj("type" to Json.str("text"), "text" to Json.str(content)))
                }
            }
            "user" -> {
                outRole = "user"
                if (content.isNotEmpty()) {
                    blocks.add(Json.obj("type" to Json.str("text"), "text" to Json.str(content)))
                }
            }
            "assistant" -> {
                outRole = "assistant"
                if (content.isNotEmpty()) {
                    blocks.add(Json.obj("type" to Json.str("text"), "text" to Json.str(content)))
                }
                val toolCalls = input.obj("tool_calls")?.arrayValue ?: emptyList()
                for (call in toolCalls) {
                    val callMap = call.objectValue ?: continue
                    val function = callMap.obj("function")?.objectValue
                    val arguments = function?.str("arguments") ?: ""
                    blocks.add(
                        Json.obj(
                            "type" to Json.str("tool_use"),
                            "id" to Json.str(callMap.str("id") ?: ""),
                            "name" to Json.str(function?.str("name") ?: ""),
                            "input" to (if (arguments.isEmpty()) Json.obj() else parseOrNull(arguments) ?: Json.obj())
                        )
                    )
                }
            }
            "tool" -> {
                outRole = "user"
                val block = LinkedHashMap<String, Json>()
                block["type"] = Json.str("tool_result")
                block["tool_use_id"] = Json.str(input.str("tool_call_id") ?: "")
                block["content"] = Json.str(content)
                blocks.add(Json.Obj(block))
            }
            else -> throw TranslateException("openai", "anthropic", "unknown role $role")
        }
        return Json.obj("role" to Json.str(outRole), "content" to Json.arr(blocks))
    }

    /**
     * Converts an Anthropic Message to one or more OpenAI
     * ChatMessages.
     *
     * The list is because Anthropic's tool_result blocks live on a
     * *user* message while OpenAI uses *tool* messages.
     */
    fun anthropicToOpenAIMessage(input: Json.Obj): Json.Arr {
        val role = input.str("role") ?: ""
        if (role != "user" && role != "assistant") {
            throw TranslateException("anthropic", "openai", "unknown role $role")
        }
        val first = LinkedHashMap<String, Json>()
        first["role"] = Json.str(role)
        val out = mutableListOf<Json>()
        out.add(Json.Obj(first))

        val blocks = input.obj("content")?.arrayValue ?: emptyList()
        if (blocks.isEmpty()) return Json.arr(out)

        val text = StringBuilder()
        val toolCalls = mutableListOf<Json>()
        for (block in blocks) {
            val blockMap = block.objectValue ?: continue
            when (blockMap.str("type")) {
                "text" -> text.append(blockMap.str("text") ?: "")
                "tool_use" -> toolCalls.add(
                    Json.obj(
                        "id" to Json.str(blockMap.str("id") ?: ""),
                        "type" to Json.str("function"),
                        "function" to Json.obj(
                            "name" to Json.str(blockMap.str("name") ?: ""),
                            "arguments" to Json.str(canonicalArguments(blockMap.obj("input")))
                        )
                    )
                )
                "tool_result" -> {
                    val message = LinkedHashMap<String, Json>()
                    message["role"] = Json.str("tool")
                    message["content"] = Json.str(contentString(blockMap.obj("content")))
                    message["tool_call_id"] = Json.str(blockMap.str("tool_use_id") ?: "")
                    out.add(Json.Obj(message))
                }
                else -> {
                    // An unknown block is skipped.
                }
            }
        }
        if (text.isNotEmpty()) first["content"] = Json.str(text.toString())
        if (toolCalls.isNotEmpty()) first["tool_calls"] = Json.arr(toolCalls)
        return Json.arr(out)
    }

    /**
     * Converts an Anthropic Message to a Google Gemini Content.
     *
     *   - text blocks become Parts with Text
     *   - tool_use blocks become Parts with FunctionCall
     *   - tool_result blocks become Parts with FunctionResponse
     */
    fun anthropicToGoogleContent(input: Json.Obj): Json.Obj {
        val role = input.str("role") ?: ""
        if (role != "user" && role != "assistant") {
            throw TranslateException("anthropic", "google", "unknown role $role")
        }
        val outRole = if (role == "assistant") "model" else role
        val parts = mutableListOf<Json>()
        val blocks = input.obj("content")?.arrayValue ?: emptyList()
        for (block in blocks) {
            val blockMap = block.objectValue ?: continue
            when (blockMap.str("type")) {
                "text" -> parts.add(Json.obj("text" to Json.str(blockMap.str("text") ?: "")))
                "tool_use" -> parts.add(
                    Json.obj(
                        "functionCall" to Json.obj(
                            "name" to Json.str(blockMap.str("name") ?: ""),
                            "args" to (blockMap.obj("input") ?: Json.obj())
                        )
                    )
                )
                "tool_result" -> parts.add(
                    Json.obj(
                        "functionResponse" to Json.obj(
                            "name" to Json.str(blockMap.str("tool_use_id") ?: ""),
                            "response" to Json.str(contentString(blockMap.obj("content")))
                        )
                    )
                )
                else -> {
                    // An unknown block is skipped.
                }
            }
        }
        return Json.obj("role" to Json.str(outRole), "parts" to Json.arr(parts))
    }

    /** Converts a Google Content to an Anthropic Message. */
    fun googleToAnthropicContent(input: Json.Obj): Json.Obj {
        val role = input.str("role") ?: ""
        val outRole = if (role == "model") "assistant" else role
        if (outRole != "user" && outRole != "assistant") {
            throw TranslateException("google", "anthropic", "unknown role $role")
        }
        val blocks = mutableListOf<Json>()
        val parts = input.obj("parts")?.arrayValue ?: emptyList()
        for (part in parts) {
            val partMap = part.objectValue ?: continue
            val text = partMap.str("text") ?: ""
            val functionCall = partMap.obj("functionCall")?.objectValue
            val functionResponse = partMap.obj("functionResponse")?.objectValue
            when {
                text.isNotEmpty() -> blocks.add(Json.obj("type" to Json.str("text"), "text" to Json.str(text)))
                functionCall != null -> {
                    val name = functionCall.str("name") ?: ""
                    val args = functionCall.obj("args") ?: Json.obj()
                    blocks.add(
                        Json.obj(
                            "type" to Json.str("tool_use"),
                            "id" to Json.str("call_$name"),
                            "name" to Json.str(name),
                            "input" to args
                        )
                    )
                }
                functionResponse != null -> {
                    val block = LinkedHashMap<String, Json>()
                    block["type"] = Json.str("tool_result")
                    block["tool_use_id"] = Json.str(functionResponse.str("name") ?: "")
                    block["content"] = Json.str(contentString(functionResponse.obj("response")))
                    blocks.add(Json.Obj(block))
                }
            }
        }
        return Json.obj("role" to Json.str(outRole), "content" to Json.arr(blocks))
    }

    /**
     * Converts an OpenAI message into a Google Content.
     *
     * It chains OpenAI -> Anthropic -> Google, so the two hops agree
     * with the direct conversions.
     */
    fun openAIToGoogleMessage(input: Json.Obj): Json.Obj =
        anthropicToGoogleContent(openAIToAnthropicMessage(input))

    /**
     * A tool call's arguments as the JSON text the OpenAI shape
     * carries.
     *
     * The arguments are a *string* inside the message, so nothing
     * else normalises them: the canonical JSON — sorted keys, no
     * whitespace — is the only form every SDK can produce the same
     * bytes in.
     */
    fun canonicalArguments(raw: Json?): String {
        if (raw == null) return "{}"
        if (raw is Json.Null) return "{}"
        return Canonical.write(raw)
    }

    /**
     * A content value as the string the other frameworks expect.
     *
     * A content block's content is a JSON value: usually a string,
     * sometimes an object. The OpenAI and Google shapes want a
     * string, so a JSON string is unquoted and anything else is
     * rendered as it came.
     */
    fun contentString(raw: Json?): String {
        if (raw == null) return ""
        if (raw is Json.Str) return raw.value
        if (raw is Json.Null) return ""
        return JsonWriter.write(raw)
    }

    private fun parseOrNull(text: String): Json? = try {
        JsonParser.parse(text)
    } catch (e: Exception) {
        null
    }
}

/** Raised when a conversion cannot be made. */
class TranslateException(from: String, to: String, message: String) :
    Exception("translate $from -> $to: $message")
