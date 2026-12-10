# Agent Development Notes

## Project Overview
**Device Assistant** is a cross-platform intelligent assistant for **Android** and **Desktop** (Linux / Windows / macOS) built with **Flutter / Dart**. It uses **NVIDIA NIM** (OpenAI-compatible `chat/completions`) as the default cloud inference provider, on-device `SpeechRecognizer` + `TextToSpeech` for voice, local encrypted SQLite persistence, scheduled routines, privacy-shielded automation, bidirectional PC bridging, and an Android floating overlay button.

> There is **no hybrid/on-device inference tier** — all model calls go through the configured cloud provider (NVIDIA NIM by default; OpenRouter/BYOK alternatives in Settings).

---

## Build & Test Commands

### Dependencies
```bash
flutter pub get
```

### Static Analysis
```bash
dart analyze
```

### Unit & Integration Tests
```bash
# Run all unit tests
flutter test

# Run a specific test suite
flutter test test/voice_activity_detector_test.dart
flutter test test/camera_streaming_service_test.dart
flutter test test/workflow_scheduler_service_test.dart
flutter test test/pc_bridge_client_test.dart
flutter test test/cua_driver_desktop_test.dart
flutter test test/cloud_inference_agent_test.dart
flutter test test/streaming_cot_agent_test.dart
flutter test test/device_operations_test.dart
flutter test test/chat_tab_test.dart
```

> [!CAUTION]
> Do NOT execute full compilation/assembly builds (`flutter build apk`, `flutter build linux`, etc.) unless explicitly requested by the user. Rely on `dart analyze` and `flutter test` for verification.

---

## Architecture & Subsystems

### 1. Cloud Inference & Voice (`lib/core/`)
- **Cloud Inference Agent (`lib/core/network/cloud_inference_agent.dart`)**: `CloudInferenceAgent` orchestrates streaming Chain-of-Thought and function calling through the configured cloud `Provider` (NVIDIA NIM by default). Exposes `sendPrompt` / `sendPromptResult` / `streamPrompt` yielding `InferenceStreamEvent`s (`thoughtDelta`, `textDelta`, `toolExecuted`, `finalResult`, `error`). Cloud failures surface as `error` events plus a final result whose `output` describes the failure — never silent empty responses. `isComplexTask` and `buildScopedAgent` (role-scoped sub-agents with tool allow-lists and MCP server merging) live here.
- **LLM Client (`lib/core/network/llm_client.dart`)**: OpenAI-compatible `chat/completions` client (`generateContent`, `streamGenerateContent` SSE, `testConnection`, `dartanticProvider`, `resolveModel`). Legacy `gemini-*`/`models/gemini-*` model overrides map to the configured provider model.
- **BYOK Provider Catalog (`lib/core/network/byok_provider_catalog.dart`)**: Defaults to NVIDIA NIM (`https://integrate.api.nvidia.com/v1`) with an ordered model fallback chain (`nvidia/nemotron-3-ultra-550b-a55b` → `nvidia/nemotron-3.5-super-vl-120b-a12b` → `moonshotai/kimi-k3.1-pro` → `minimaxai/minimax-m3.1-flash` → `mistralai/mistral-large-4-1t-a52b` → `z-ai/glm-5.3-flash` → `google/gemma-3-12b-it`, fast tier `z-ai/glm-5.3-flash`); OpenRouter secondary. `LlmClient.modelFallbacks` retries failed models inside `generateContent`/`streamGenerateContent`, and `CloudInferenceAgent.streamPrompt` walks primary → flash → fallback chain. Legacy ids (`hybrid`, `google`, `firebase_ai`, `gemini`, unset) resolve to NIM. `resolveActiveClient(KeyVault)` returns an `LlmClient`.
- **Agent Thought Bus (`lib/core/agent/agent_thought_bus.dart`)**: Multi-agent Chain-of-Thought event bus and speech condenser (`ThoughtCondenser`) aggregating thinking tokens, plus throttled `spokenBeatStream` beats for voice narration.
- **Voice**: Android `SpeechRecognizer` via `AndroidBridge.startHotwordListening` for STT and `speakText` (device TTS) for output. `AudioRecordingService` + `VoiceActivityDetector` (ZCR/RMS with noise floor and echo ducking) support mic capture; `CameraStreamingService` grabs periodic JPEG frames for vision turns.

### 2. Privacy & Security Shield (`lib/core/security/`)
- **Sensitive App Guard (`lib/core/security/sensitive_app_guard.dart`)**: Blocks screenshot capture, accessibility inspection, and camera streaming whenever banking apps, password managers, 2FA authenticators, SIM toolkits, or `FLAG_SECURE` windows are foregrounded.
- **KeyVault (`lib/core/security/key_vault.dart`)**: Encrypted credential store (NVIDIA NIM / OpenRouter keys + models, active provider, PC bridge settings, hotword/voice prefs, floating-button pref, DB passphrase). API keys are always masked in Settings — there is no show/hide toggle.

### 3. Local Persistence & Scheduling (`lib/core/database/`, `lib/core/workflow/`)
- **Local Database (`lib/core/database/local_database.dart`)**: SQLite persistence managing memories, plans, execution audit logs, workflows, and scheduled workflows.
- **Workflow Scheduler (`lib/core/workflow/workflow_scheduler_service.dart`)**: Evaluates scheduled tasks, updates execution intervals, and dispatches routine steps.

### 4. Tool Execution, Device Operations, Desktop CUA Driver & PC Bridge (`lib/features/tools/`, `lib/platform/`, `lib/core/network/`)
- **Tool Dispatcher (`lib/features/tools/tool_dispatcher.dart`)**: Central execution dispatcher with argument validation, undo journaling, rate limiting, dangerous-tool confirmation gating, and `llmClient`/`dartanticAgent`-backed synthesis (web_search, vision analysis, planning).
- **Device Operations Service (`lib/platform/common/device_operations_service.dart`, `lib/platform/android/android_bridge.dart`)**: Cross-platform hardware and OS operations across Android, Linux, Windows, and macOS, plus Android flashlight, alarms, timers, calendar events, share sheet, overlay permission, and the floating button channel (`setFloatingButton`, `canDrawOverlays`, `openOverlayPermissionSettings`).
- **Floating Overlay (`android/.../FloatingButtonOverlay.kt`)**: Draggable mic bubble rendered via `SYSTEM_ALERT_WINDOW` by `AssistantForegroundService` (`ACTION_SHOW/HIDE_FLOATING_BUTTON`), toggled from Settings and auto-shown on launch when enabled.
- **CUA Driver Client & Desktop Automation (`lib/platform/desktop/cua_driver_client.dart`, `lib/platform/desktop/desktop_automation_service.dart`)**: `cua-driver mcp` over stdio JSON-RPC 2.0 for background computer use, Windows UIA / Linux AT-SPI inspection, privacy-shielded window snapshots.
- **PC Bridge Client (`lib/core/network/pc_bridge_client.dart`)**: Connects to the PC Assistant host for remote delegation, shared memories/workflows, and mobile confirmation of dangerous PC actions.

### 5. UI Architecture (`lib/features/ui/`)
- **Adaptive Material 3 Expressive & Cupertino System Theme (`lib/features/ui/theme/zen_theme.dart`, `lib/features/ui/widgets/adaptive_components.dart`)**: OS-adaptive controls synchronized with system Light/Dark themes.
- **`HomeScreen` (`lib/features/ui/screens/home_screen.dart`)**: Voice-orb UI — live transcript, mic/camera/text controls, collapsible tool disclosure cards with 1-tap undo, PC approval cards, and inline error bubbles fed by `InferenceStreamEvent.error`.
- **Agent-managed features**: Memory, task plans, and recurring workflows have no dedicated tabs — exposed to the model through `ToolDefinitions` and executed by `ToolDispatcher`.

---

## CI/CD (`.github/workflows/ci_cd.yml`)
- `resolve-version` job derives `app_version` from `v*` tags (`v1.2.3` → `1.2.3`); non-tag builds use the `pubspec.yaml` version.
- Build jobs pass `--build-name`/`--build-number`; artifacts are named `device-assistant-<version>-<platform>`.
- `create-release` publishes a GitHub Release with all platform assets when `is_release == 'true'`.
- Cloud key is injected as `--dart-define=NVIDIA_API_KEY` from the `NVIDIA_API_KEY` repo secret (also `NIM_API_KEY`/`OPENROUTER_API_KEY` env fallbacks in `KeyVault`).
