# Agent Development Notes

## Project Overview
**Device Assistant** is a cross-platform on-device intelligent assistant for **Android** and **Desktop** (Linux / Windows / macOS) built with **Flutter / Dart**. It integrates low-latency multimodal speech-to-speech (Gemini Live), local encrypted SQLite persistence, scheduled routines, privacy-shielded automation, and bidirectional PC bridging.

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
flutter test test/hybrid_inference_dartantic_test.dart
flutter test test/streaming_cot_agent_test.dart
flutter test test/device_operations_test.dart
flutter test test/chat_tab_test.dart
```

> [!CAUTION]
> Do NOT execute full compilation/assembly builds (`flutter build apk`, `flutter build linux`, etc.) unless explicitly requested by the user. Rely on `dart analyze` and `flutter test` for verification.

---

## Architecture & Subsystems

### 1. Multimodal Real-Time Streaming & Hybrid AI (`lib/core/`)
- **Dartantic + Firebase AI Logic Hybrid Agent (`lib/core/network/dartantic_firebase_agent.dart`)**: Orchestrates streaming Hybrid Inference (`streamHybridPrompt` / `sendHybridPrompt`) across **on-device models** (when available), **`gemini-4-hydrogen`** (primary Gemini 4 agentic, 1M unified context, Computer Use, multimodal vision, streaming Chain-of-Thought, and multi-step `Tool` engine), and **`gemini-3.8-flash`** (fast Flash tier & automatic failover) via `dartantic_ai` + `dartantic_firebase_ai` `FirebaseAIProvider` (with `GoogleProvider` and SSE `:streamGenerateContent?alt=sse` fallbacks). Deprecated `gemini-2.5-flash` IDs are automatically upgraded.
- **Agent Thought Bus (`lib/core/agent/agent_thought_bus.dart`)**: Unified multi-agent Chain-of-Thought (CoT) event bus and speech condenser (`ThoughtCondenser`) aggregating live thinking tokens across Hydrogen, Flash, sub-agents, and CUA routines, plus throttled `spokenBeatStream` beats for idle voice narration.
- **Gemini Live Client (`lib/core/network/gemini_live_client.dart`)**: Bidirectional 24 kHz 16-bit PCM streaming over WebSocket powered by **`gemini-3.8-live`** with immediate barge-in audio flushing, asynchronous `NON_BLOCKING` function calling (`WHEN_IDLE` response scheduling), and idle CoT narration.
- **Voice Activity Detector (`lib/core/audio/voice_activity_detector.dart`)**: Zero-Crossing Rate (ZCR) and RMS-based speech detection with dynamic ambient noise floor estimation, pre-roll buffering, and acoustic echo ducking during speaker playback.
- **Audio Recording Pipeline (`lib/core/audio/audio_recording_service.dart`)**: Captures mic frames and routes them through VAD gating.
- **Camera Streaming Service (`lib/core/video/camera_streaming_service.dart`)**: Periodic 1–2 FPS JPEG grabber for vision grounding into Gemini Live, gated by privacy shields.

### 2. Privacy & Security Shield (`lib/core/security/`)
- **Sensitive App Guard (`lib/core/security/sensitive_app_guard.dart`)**: Blocks screenshot capture, accessibility inspection, and camera streaming whenever banking apps, password managers, 2FA authenticators, SIM toolkits, or `FLAG_SECURE` windows are foregrounded.

### 3. Local Persistence & Scheduling (`lib/core/database/`, `lib/core/workflow/`)
- **Local Database (`lib/core/database/local_database.dart`)**: SQLite persistence managing memories, plans, execution audit logs, workflows, and scheduled workflows.
- **Workflow Scheduler (`lib/core/workflow/workflow_scheduler_service.dart`)**: Evaluates scheduled tasks, updates execution intervals, and dispatches routine steps.

### 4. Tool Execution, Device Operations, Desktop CUA Driver & PC Bridge (`lib/features/tools/`, `lib/platform/`, `lib/core/network/`)
- **Tool Dispatcher (`lib/features/tools/tool_dispatcher.dart`)**: Central execution dispatcher with argument validation, undo journaling, rate limiting, and dangerous tool confirmation gating.
- **Device Operations Service (`lib/platform/common/device_operations_service.dart`, `lib/platform/android/android_bridge.dart`)**: Cross-platform hardware and OS operations across Android, Linux, Windows, and macOS (clipboard with privacy-shield gating and undo, battery, storage, audio volume with undo, ringer mode, media playback, display brightness, URLs/paths, system settings panels, network details, screen lock, plus Android flashlight, alarms, timers, calendar events, and system share sheet).
- **CUA Driver Client & Desktop Automation (`lib/platform/desktop/cua_driver_client.dart`, `lib/platform/desktop/desktop_automation_service.dart`)**: Communicates with `cua-driver mcp` over `stdio` JSON-RPC 2.0 on Linux and Windows for background computer use (synthetic cursor, non-focus-stealing input), Windows UIA / Linux AT-SPI accessibility tree inspection (`element_token`), and privacy-shielded window state snapshots.
- **PC Bridge Client (`lib/core/network/pc_bridge_client.dart`)**: Connects to the PC Assistant host for remote delegation, shared memories/workflows, and 1-tap mobile confirmation of dangerous PC actions.

### 5. UI Architecture (`lib/features/ui/`)
- **Adaptive Material 3 Expressive & Cupertino System Theme (`lib/features/ui/theme/zen_theme.dart`, `lib/features/ui/widgets/adaptive_components.dart`)**: Automatically adapts controls, navigation transitions, and typography by OS (`Cupertino` on macOS/iOS; `Material 3 Expressive` on Android/Linux/Windows) synchronized with system Light/Dark themes (`ThemeMode.system`).
- **`HomeScreen` (`lib/features/ui/screens/home_screen.dart`)**: Single-page Gemini Live-style UI — animated voice orb, live transcript, camera/mic/text controls, collapsible tool disclosure cards with 1-tap undo, and PC approval cards. Shield and Settings open as pushed routes (mobile) or centered modal sheets (wide desktop) rather than tabs.
- **Agent-managed features**: Memory, task plans, and recurring workflows intentionally have no dedicated tabs. They are exposed to the model through `ToolDefinitions` and executed by `ToolDispatcher`.
