package com.veldrine.zen_ai

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import netmesh.AgentCard
import netmesh.CardOpts
import netmesh.Json
import netmesh.JsonParser
import netmesh.JsonWriter
import netmesh.KeyPair
import netmesh.Mesh
import netmesh.Server
import netmesh.ServerOptions
import netmesh.SkillHandler
import netmesh.newAgentCard
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Owns the NetMesh runtime on Android.
 *
 * The Kotlin SDK (vendored under `netmesh/`, NetMesh v1.31.0) is
 * client-first but does have a [Server] since v1.27. This singleton
 * keeps one identity (Ed25519 seed persisted in SharedPreferences),
 * one [Mesh] for outbound calls and one [Server] for inbound skill
 * requests. It is started/stopped by [AssistantForegroundService] so
 * the mesh survives the Flutter UI lifecycle, and bridged to Dart
 * over the `com.veldrine.zen_ai/netmesh` MethodChannel and the
 * `com.veldrine.zen_ai/netmesh_dart` callback channel.
 *
 * Inbound skill requests are forwarded to Dart: the Kotlin
 * [SkillHandler] invokes `handleSkillRequest` on the Dart channel
 * and blocks (bounded) for the result, so Dart's ToolDispatcher can
 * answer with real capability results.
 */
object NetMeshRuntime {
    private const val PREFS = "netmesh_prefs"
    private const val KEY_SEED = "identity_seed_hex"
    private const val SKILL_TIMEOUT_MS = 55_000L

    /** Channel the runtime invokes on Dart for inbound skill calls. */
    const val DART_CHANNEL = "com.veldrine.zen_ai/netmesh_dart"

    @Volatile
    var dartChannel: MethodChannel? = null

    @Volatile
    var eventSink: io.flutter.plugin.common.EventChannel.EventSink? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private val io = Executors.newCachedThreadPool { r ->
        Thread(r, "netmesh-io").apply { isDaemon = true }
    }

    private val lock = Any()

    @Volatile
    private var mesh: Mesh? = null

    @Volatile
    private var server: Server? = null

    @Volatile
    private var keyPair: KeyPair? = null

    @Volatile
    private var card: AgentCard? = null

    /** peerId -> "host:port" for peers Dart asked us to remember. */
    private val knownPeers = ConcurrentHashMap<String, String>()

    private var lastContext: Context? = null

    private val dialed = ConcurrentHashMap<String, Boolean>()

    val isRunning: Boolean get() = mesh != null

    val peerId: String? get() = keyPair?.peerId

    // ----- lifecycle ---------------------------------------------------------

    /**
     * Starts (or returns the running) mesh+server.
     *
     * [capabilities] go on the signed card — they are the admission
     * ceiling for inbound calls. [advertise] enables the DNS-SD
     * responder (off by default: Android Doze drops multicast).
     */
    fun ensureStarted(
        context: Context,
        displayName: String,
        capabilities: List<String>,
        port: Int,
        advertise: Boolean,
        expectedPeer: String,
    ): Map<String, Any?> {
        synchronized(lock) {
            if (mesh != null) {
                return status()
            }
            // The Kotlin SDK uses the JDK's Ed25519/X25519 providers,
            // which Android only ships on API 33+. Older devices get a
            // clear error rather than a NoSuchAlgorithmException deep
            // in the handshake.
            if (android.os.Build.VERSION.SDK_INT < 33) {
                throw IllegalStateException(
                    "netmesh: requires Android 13 (API 33)+ for Ed25519/X25519"
                )
            }
            val appContext = context.applicationContext
            lastContext = appContext
            val kp = loadOrCreateIdentity(appContext)
            val agentCard = newAgentCard(
                kp,
                CardOpts()
                    .withDisplayName(displayName)
                    .withCapabilities(capabilities)
                    .withSupportedProtocols(listOf("netmesh/1")),
            )

            val serverOptions = ServerOptions()
            serverOptions.host = "0.0.0.0"
            serverOptions.port = port
            serverOptions.advertise = advertise
            if (expectedPeer.isNotEmpty()) {
                serverOptions.expectedPeer = expectedPeer
            }
            serverOptions.authorize = { peer, skill ->
                val dangerousSkills = setOf(
                    "run_shell_command", "shizuku_execute",
                    "execute_action_waterfall", "send_sms", "call_contact",
                    "make_call", "operate_dialer", "delete_workflow",
                    "cancel_scheduled_workflow", "forget", "forget_topic",
                    "revoke_device_admin", "set_default_assistant",
                    "request_device_admin", "unlock_device", "computer_use",
                    "cua_act", "click_element", "touch_gesture", "input_text",
                    "navigate", "capture_screen", "inspect_screen",
                    "capture_screen_som", "open_application", "open_url",
                    "open_path", "set_clipboard", "create_mission",
                    "advance_mission", "pause_mission", "resume_mission",
                    "cancel_mission", "delete_mission", "execute_plan",
                    "plan_task"
                )
                if (dangerousSkills.contains(skill)) {
                    "NetMesh denied dangerous skill \"$skill\" for peer $peer"
                } else {
                    // Dart's ToolDispatcher is the final policy layer for
                    // non-dangerous skills.
                    null
                }
            }
            serverOptions.onPeer = { peer, address ->
                knownPeers[peer] = address
                emitEvent("peer_found", mapOf("peerId" to peer, "address" to address))
            }

            val serverHandler = SkillHandler { request ->
                forwardSkillRequest(request)
            }
            val srv = Server(kp, agentCard, serverOptions, serverHandler)
            val boundPort = srv.start()

            val meshOptions = netmesh.MeshOptions()
            meshOptions.name = displayName
            meshOptions.capabilities = capabilities
            meshOptions.deadline = java.time.Duration.ofSeconds(30)
            if (expectedPeer.isNotEmpty()) {
                meshOptions.expectedPeer = expectedPeer
            }
            val m = Mesh(kp, agentCard, meshOptions)

            // Remember the configuration so the foreground service can
            // bring the mesh back after a process restart.
            appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putBoolean("enabled", true)
                .putString("display_name", displayName)
                .putString("capabilities", capabilities.joinToString(","))
                .putInt("port", port)
                .putBoolean("advertise", advertise)
                .putString("expected_peer", expectedPeer)
                .apply()

            keyPair = kp
            card = agentCard
            server = srv
            mesh = m

            emitEvent(
                "started",
                mapOf(
                    "peerId" to kp.peerId,
                    "port" to boundPort,
                    "advertise" to advertise,
                ),
            )
            return status() + mapOf("boundPort" to boundPort)
        }
    }

    fun stop() {
        synchronized(lock) {
            lastContext?.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                ?.edit()?.putBoolean("enabled", false)?.apply()
            val m = mesh
            val s = server
            mesh = null
            server = null
            keyPair = null
            card = null
            dialed.clear()
            try {
                s?.close()
            } catch (_: Exception) {
            }
            try {
                m?.close()
            } catch (_: Exception) {
            }
            if (m != null || s != null) {
                emitEvent("stopped", emptyMap())
            }
        }
    }

    // ----- outbound ----------------------------------------------------------

    /**
     * Calls a skill on a peer. Blocking — call off the main thread.
     * Returns the result as a JSON string.
     */
    fun callSkill(peerId: String, skill: String, paramsJson: String): String {
        val m = mesh ?: throw IllegalStateException("netmesh: not started")
        val params = try {
            JsonParser.parse(paramsJson) as? Json.Obj ?: Json.Obj(linkedMapOf())
        } catch (e: Exception) {
            throw IllegalArgumentException("netmesh: params are not a JSON object")
        }
        ensureDialed(m, peerId)
        val result = m.call(peerId, skill, params)
        return JsonWriter.write(result)
    }

    /** Remembers a peer address so [callSkill] can dial it. */
    fun addPeer(peerId: String, address: String) {
        knownPeers[peerId] = address
    }

    fun peers(): List<Map<String, Any?>> {
        val m = mesh ?: return emptyList()
        return m.peers().map { info ->
            mapOf(
                "peerId" to info.peerId,
                "address" to info.address,
                "displayName" to (info.card?.displayName ?: ""),
                "capabilities" to (info.card?.capabilities ?: emptyList<String>()),
            )
        }
    }

    fun status(): Map<String, Any?> = mapOf(
        "running" to isRunning,
        "peerId" to (keyPair?.peerId ?: ""),
        "peers" to peers(),
    )

    // ----- inbound -----------------------------------------------------------

    /**
     * Forwards a skill request to Dart and waits for the answer.
     * Runs on a server worker thread; never on main.
     */
    private fun forwardSkillRequest(request: netmesh.Request): Json.Obj {
        val channel = dartChannel
            ?: return Json.Obj(linkedMapOf("error" to Json.str("netmesh: no Dart channel")))
        val args = mapOf(
            "peer" to request.peer,
            "skill" to request.skill,
            "params" to JsonWriter.write(request.params),
            "requestId" to request.requestId,
            "sessionId" to request.sessionId,
        )
        val latch = CountDownLatch(1)
        val resultHolder = arrayOfNulls<Any>(1)

        mainHandler.post {
            channel.invokeMethod(
                "handleSkillRequest",
                args,
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        resultHolder[0] = result
                        latch.countDown()
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        resultHolder[0] = mapOf("error" to (errorMessage ?: errorCode))
                        latch.countDown()
                    }

                    override fun notImplemented() {
                        resultHolder[0] = mapOf("error" to "netmesh: Dart handler not implemented")
                        latch.countDown()
                    }
                },
            )
        }

        if (!latch.await(SKILL_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
            return Json.Obj(
                linkedMapOf("error" to Json.str("netmesh: the Dart handler timed out")),
            )
        }
        val result = resultHolder[0]
        if (result is Map<*, *>) {
            val error = result["error"]
            if (error != null) {
                throw netmesh.MeshException(error.toString())
            }
            val payload = result["result"] as? String
            if (payload != null) {
                return try {
                    JsonParser.parse(payload) as? Json.Obj
                        ?: Json.Obj(linkedMapOf())
                } catch (_: Exception) {
                    Json.Obj(linkedMapOf())
                }
            }
        }
        return Json.Obj(linkedMapOf())
    }

    // ----- helpers ------------------------------------------------------------

    /**
     * Restarts the mesh if it was enabled before the process died.
     * Called from [AssistantForegroundService.onCreate]; runs off the
     * main thread because binding sockets must not block service
     * creation.
     */
    fun autoStart(context: Context) {
        val appContext = context.applicationContext
        val prefs = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!prefs.getBoolean("enabled", false)) return
        io.execute {
            try {
                ensureStarted(
                    appContext,
                    prefs.getString("display_name", "device-assistant") ?: "device-assistant",
                    (prefs.getString("capabilities", "") ?: "")
                        .split(',')
                        .filter { it.isNotEmpty() },
                    prefs.getInt("port", 0),
                    prefs.getBoolean("advertise", false),
                    prefs.getString("expected_peer", "") ?: "",
                )
            } catch (_: Exception) {
                // The service stays up; Dart can retry via "start".
            }
        }
    }

    private fun ensureDialed(m: Mesh, peerId: String) {
        if (dialed.putIfAbsent(peerId, true) != null) return
        val address = knownPeers[peerId]
            ?: throw IllegalArgumentException("netmesh: unknown peer \"$peerId\" — addPeer first")
        try {
            m.dial(address, peerId)
        } catch (e: Exception) {
            dialed.remove(peerId)
            throw e
        }
    }

    private fun emitEvent(type: String, data: Map<String, Any?>) {
        val sink = eventSink ?: return
        mainHandler.post {
            sink.success(mapOf("type" to type, "data" to data))
        }
    }

    private fun loadOrCreateIdentity(context: Context): KeyPair {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val hex = prefs.getString(KEY_SEED, null)
        if (hex != null) {
            try {
                return KeyPair.fromSeed(hexToBytes(hex))
            } catch (_: Exception) {
                // Corrupt seed — mint a new identity.
            }
        }
        val kp = KeyPair.generate()
        kp.seedBytes?.let { seed ->
            prefs.edit().putString(KEY_SEED, bytesToHex(seed)).apply()
        }
        return kp
    }

    private fun hexToBytes(hex: String): ByteArray {
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) {
            out[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
        return out
    }

    private fun bytesToHex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it) }
}
