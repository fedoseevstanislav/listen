# Listen

Minimal, low-power native macOS meeting recorder, transcriber, and notes app — designed in pure Swift and SwiftUI.

> **Status: Active pre-release build (`v0.x`).** Pre-build RU+EN STT, diarization, voiceprint, and Apple Silicon M5 ANE benchmarks are complete, and the 4 load-bearing invariants are pinned in [docs/CONTRACTS.md](docs/CONTRACTS.md). Milestone 1 implementation is underway.

## Planned Capabilities & Design Targets

- **Apple-clean native macOS app:** Pure Swift/SwiftUI design targeting low idle footprint (target ~20 MB RAM, near-zero idle CPU, zero Electron or WebView overhead) for minimal MacBook Air battery draw.
- **Bot-free dual-track capture:** Local microphone and system audio via macOS Core Audio Process Tap (`CATapDescription`) with Bluetooth HFP/device-change recovery and `SCStream` fallback. Archived raw audio stays strictly in a Mac-only local store with configurable retention (TTL) and is never placed in export folders.
- **Cloud default + built-in Privacy Mode:** Pluggable cloud STT adapters (AssemblyAI, ElevenLabs, Deepgram, OpenAI) with Silero VAD gating by default (sending VAD-gated speech audio to the configured cloud STT provider), plus one-click **Privacy Mode** running local Apple Neural Engine STT (`FluidAudio` Parakeet) with zero cloud STT, zero cloud LLM/CLI calls, and physical isolation outside the export folder.
- **Hybrid speaker diarization + growing voiceprint library:** Deterministic local/remote track split, acoustic diarization for offline rooms and multi-speaker shared devices (local mic or remote), opportunistic Zoom active-speaker hints, and a Mac-only SQLite multi-sample embedding database (`WeSpeaker` / `CAM++`) that improves whenever you label a speaker.
- **Screen-share detection & change-triggered screenshots:** On-demand `SCScreenshotManager` perceptual-diff capture active only while a screen share is visible.
- **Multi-calendar auto-start + call detection:** Direct multi-account Google Calendar OAuth (2+ accounts in macOS Keychain) plus optional Apple Calendar (`EventKit`) and active-call detection.
- **Notes, AI enhancement, transcript chat & dictation:** Manual notes enhanced with the transcript, interactive transcript chat powered by local `codex` CLI or pluggable LLM APIs (standard mode), plus global-hotkey voice-to-text dictation in any macOS text field.
- **Decoupled local file contract:** Standard meetings stream progressive `live.jsonl`, `manifest.json`, finalized `meeting.md`, and `screenshots/` to a clean local export folder so any external sync or automation stays independent of the app.

## Links

- Architecture overview: [ARCHITECTURE.md](ARCHITECTURE.md)
- Active roadmap & program tracker: [Issue #1](https://github.com/fedoseevstanislav/listen/issues/1)

## License

[MIT](LICENSE)
