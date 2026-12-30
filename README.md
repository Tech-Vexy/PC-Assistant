# Device Assistant

Cross-platform intelligent assistant for **Android** and **Desktop** (Linux / Windows), built with **Flutter / Dart**. The Dart code also contains macOS desktop branches, but the repo has no `macos/` runner folder, so macOS builds are not available yet.

It uses **NVIDIA NIM** (OpenAI-compatible `chat/completions`) as the default cloud inference provider, with OpenRouter and other BYOK providers available in Settings. There is no hybrid or on-device inference tier: all model calls go to the configured cloud provider. Voice has two paths: the default uses Android `SpeechRecognizer` and device `TextToSpeech`; optional cloud LiveTalk uses Deepgram for speech-to-text and Cartesia or ElevenLabs for text-to-speech. Memory, plans, workflows, and audit logs are stored in local encrypted SQLite.

---

## Architecture Overview

```
+-------------------------------------------------------------------+
|                        HomeScreen (UI)                            |
|   Voice orb | Transcript | Camera | Text input | Approval cards   |
+--------------------------------+----------------------------------+
                                 |
        +------------------------+-------------------------+
        |                        |                         |
+-------v--------+    +----------v---------+    +----------v---------+
| CloudInference |    |   ToolDispatcher   |    |   Ui / Theme       |
| Agent          |--->| Policy gate,       |    | Material 3 /       |
| Streaming CoT  |    | tools, undo, audit |    | Cupertino adaptive |
+-------+--------+    +----+----------+----+    +--------------------+
        |                  |          |
        |                  |          +--> DeviceOperationsService
        |                  |          |      (Android Bridge / Desktop)
        |                  |          +--> PcBridgeClient / LocalBridgeDaemon
        |                  |          +--> NetMeshNode / NetMeshKotlinBridge
        |                  |
+-------v--------+    +----v----------------+
| LlmClient      |    | LocalDatabase       |
| NIM/OpenRouter |    | SQLite + SQLCipher  |
| fallback chain |    | memories, runs,     |
| SSE streaming  |    | missions, workflows |
+----------------+    +---------------------+
```

---

## Core Capabilities

### 1. Cloud Inference & Voice
- **CloudInferenceAgent**: streaming Chain-of-Thought and function calling through the configured cloud provider. Yields `thoughtDelta`, `textDelta`, `toolExecuted`, `finalResult`, and `error` events. Cloud failures surface as error events and a final result that describes the failure.
- **Model fallback chain**: primary model, then fast tier, then the remaining chain (see `lib/core/network/byok_provider_catalog.dart`). `LlmClient` also retries failed fallback models on non-streaming and streaming paths.
- **Voice**: two paths. The default uses Android `SpeechRecognizer` for speech-to-text and device `TextToSpeech` for output. Optional cloud LiveTalk (`lib/core/voice/`) coordinates `AudioRecordingService` (24 kHz PCM, `VoiceActivityDetector` with echo ducking), `AudioPlaybackService`, and pluggable streaming providers: `DeepgramSttProvider`, `CartesiaTtsProvider`, and `ElevenLabsTtsProvider`. Provider choice and keys live in Settings under "Cloud Voice (LiveTalk)". `VoiceSessionManager` owns the shared session lifecycle for the home orb and `VoiceScreen`. `CameraStreamingService` grabs periodic JPEG frames for vision turns.

### 2. Privacy & Security Shield
- **SensitiveAppGuard**: blocks screenshot capture, accessibility inspection, and camera streaming when banking apps, password managers, 2FA authenticators, SIM toolkits, or `FLAG_SECURE` windows are in the foreground.
- **KeyVault**: encrypted credential store for provider keys, model names, PC bridge settings, pairing tokens, NetMesh seed, and voice preferences. API keys stay masked in Settings.
- **AgentPolicyEngine**: pre-execution gate in `ToolDispatcher.dispatch`. Blocks catastrophic shell patterns (fork bombs, root/home `rm -rf`, `mkfs`, raw-device `dd`, power commands), enforces per-tool rate limits, and classifies tool risk.
- **Database passphrase**: the database refuses to open in plaintext when encryption is unavailable or the passphrase is wrong.

### 3. Agent Runtime
- **Trajectory Journal**: persists each `streamPrompt` turn to `agent_runs` and `agent_run_events` for replay and debugging. Exposed through `list_agent_runs`, `get_agent_run`, and `search_agent_runs`.
- **Conversation History**: recent persisted turns are replayed to the model under count/character budgets, so follow-ups keep context without unbounded prompt growth.
- **Workspace Context Files**: `AGENTS.md`, `SOUL.md`, `IDENTITY.md`, `USER.md`, and `MEMORY.md` in the app-support workspace are injected into every system prompt as standing persona/instruction context.
- **Context Expander**: Hermes-style `@`-references — `@path/to/file` and `@https://…` — are inlined into the prompt before inference (size-capped, failures leave the token untouched).
- **Mission Engine**: resumable long-running objectives stored in `missions`. `advance_mission` runs a bounded number of steps per call and saves the cursor, so missions survive restarts. A failed step stalls the mission; 3 consecutive failures fail it. `resume_mission` retries.
- **Self-Critique Replanning**: `execute_plan` accepts `max_replans` (default 2, max 5). On a failed step, the planner critiques the plan and revises the remaining steps.
- **Sub-Agent Orchestration**: role-scoped sub-agents with tool allow-lists and MCP server merging. Deny-by-default: an empty allow-list grants no tools.
- **Agent Thought Bus**: aggregates thinking tokens and emits throttled spoken beats for voice narration.

### 4. Tool Execution & Device Operations
- **ToolDispatcher**: central dispatcher with argument validation, policy checks, dangerous-tool confirmation gating, undo journaling, rate limiting, and audit logging.
- **DeviceOperationsService** (`lib/platform/common/`): cross-platform hardware and OS operations. Android extras include flashlight, alarms, timers, calendar events, share sheet, overlay permission, floating mic button, and Quick Settings tile.
- **CUA Driver Client & Desktop Automation**: `cua-driver mcp` over stdio JSON-RPC 2.0 for background computer use, Windows UIA / Linux AT-SPI inspection, and privacy-shielded window snapshots.

### 5. Cross-Device Bridging
- **Local Bridge Daemon**: embedded in-process bridge host for desktop builds. Serves `/health`, `/api/discovery` (public), and token-protected `/test-tool`, `/api/approvals*`, `/api/events`, `/api/store/*`, `/ws/session`. Runs HTTPS/WSS when a TLS identity is available, with a plaintext listener alongside for compatibility.
- **TLS Pinning**: clients pin the server certificate by SHA-256 fingerprint of the DER (TOFU). The fingerprint is advertised in `/health`, `/api/discovery`, and the UDP beacon.
- **PC Bridge Client**: connects to a remote PC Assistant host for delegation, shared memories/workflows, and mobile approval of dangerous PC actions.
- **Approval Popups**: pending remote approvals surface as modal dialogs over any screen (`ApprovalCenter` + `ApprovalGateHost`), not just the chat view. Sensitive actions (shell, SMS/calls, device-admin, remote GUI control, screen capture) require biometric or device-PIN verification before approving. While the app is backgrounded, pending approvals also appear as heads-up notifications with inline Approve/Deny actions; sensitive items only offer a Review action so verification can't be bypassed.
- **NetMesh**: encrypted peer-to-peer mesh (Ed25519 identity, X25519 key exchange, XChaCha20-Poly1305 sessions, DNS-SD discovery). Dart SDK in `lib/core/network/netmesh/`, Android Kotlin SDK under `android/app/src/main/kotlin/netmesh/`. `delegate_to_pc` tries NetMesh first and falls back to the PC bridge.
- **Pairing & Auth**: `KeyVault` mints and rotates the daemon pairing token. Clients send it as the `X-Zen-Auth-Token` header, including on the WebSocket handshake (a legacy `?token=` query parameter is still accepted for older companions).
- **Cross-Device Sync**: layered sync over `/ws/session` for memory, notifications, clipboard, and files (`lib/core/sync/`). Per-device layer toggles and resume cursors keep devices in step after gaps. `files` is opt-in, and its mutating operations need daemon approval.

### 6. Local Persistence & Scheduling
- **LocalDatabase**: SQLite/SQLCipher storage for memories, plans, audit logs, workflows, scheduled workflows, agent runs, and missions.
- **WorkflowSchedulerService**: evaluates due schedules, runs each workflow through the dispatcher, and updates the next run time and last status.
- **WorkflowPatternMiner**: watches the agent trajectory journal and automatically saves tool sequences you repeat (3+ times) as reusable, versioned workflow skills — no manual `learn_skill` call needed.

### 7. UI
- Adaptive Material 3 Expressive and Cupertino controls that follow the system light/dark theme.
- `HomeScreen`: voice-orb UI with live transcript, mic/camera/text controls, collapsible tool cards with one-tap undo, approval popups with biometric step-up, and inline error bubbles.
- `settings_screen.dart`: provider keys and models, PC bridge and pairing, NetMesh peer management, voice and floating-button preferences, and diagnostics.

---

## Project Structure

```
device_assistant/
|-- android/app/src/main/kotlin/
|   |-- com/veldrine/zen_ai/            # MainActivity, services, tile, overlay, bridge
|   `-- netmesh/                        # Vendored Kotlin NetMesh SDK
|-- lib/
|   |-- core/
|   |   |-- agent/                      # Thought bus, trajectory journal, mission engine
|   |   |-- audio/                      # Recording, playback, VAD, echo guard
|   |   |-- database/                   # LocalDatabase
|   |   |-- device_context/             # Capability registry, inventory, live state
|   |   |-- intent/                     # Intent compiler and router
|   |   |-- memory/                     # Memory extraction, recall, vectors
|   |   |-- messaging/                  # Notification messaging
|   |   |-- network/                    # LlmClient, CloudInferenceAgent, bridge, NetMesh
|   |   |-- security/                   # KeyVault, sensitive app guard, policy engine
|   |   |-- skills/, vision/, video/
|   |   `-- workflow/                   # Workflow scheduler
|   |-- features/
|   |   |-- tools/                      # Tool definitions and dispatcher
|   |   `-- ui/                         # Screens, theme, adaptive widgets
|   |-- platform/
|   |   |-- android/                    # Dart interface to native Android services
|   |   |-- common/                     # DeviceOperationsService
|   |   |-- desktop/                    # CUA driver, automation, tray/hotkeys
|   |   `-- generated/                  # Pigeon-generated platform APIs
|   `-- main.dart
|-- test/                               # Unit and integration tests
|-- vendor/netmesh/                     # NetMesh conformance vectors
`-- .github/workflows/ci_cd.yml         # CI build and release pipeline
```

---

## Build & Test

```bash
flutter pub get      # install dependencies
dart analyze         # static analysis
flutter test         # unit and integration tests
```

Do not run full platform builds (`flutter build apk`, `flutter build linux`, etc.) unless you need a binary. `dart analyze` and `flutter test` are enough for day-to-day checks.

## CI/CD

- `resolve-version` takes the version from `v*` tags (`v1.2.3` becomes `1.2.3`); other builds use the `pubspec.yaml` version.
- Build artifacts are named `device-assistant-<version>-<platform>`.
- Tagged builds publish a GitHub Release with all platform assets.
- The cloud key comes from the `NVIDIA_API_KEY` repository secret (also `--dart-define=NVIDIA_API_KEY`); `KeyVault` also reads `NIM_API_KEY` and `OPENROUTER_API_KEY` from the environment.
