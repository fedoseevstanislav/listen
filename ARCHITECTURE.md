# Listen — Architecture Overview

**Status:** Pre-build baseline (the 4 load-bearing invariants will be pinned in `docs/CONTRACTS.md` after Track A/B empirical spikes).  
**Program tracker:** [Issue #1](https://github.com/fedoseevstanislav/listen/issues/1)

## 1. Design Principles

1. **Minimal power & speed first:** Pure Swift/SwiftUI binary targeting low idle footprint (~20 MB RAM, ~0% idle CPU); zero Electron, WebView, or resident Python daemons. Local ML targets the Apple Neural Engine (ANE) via CoreML (`FluidAudio`), never hot-looping GPU/CPU.
2. **Strict local/sync separation:** Listen owns local capture, transcription, diarization, notes, and a clean on-disk export contract. External sync bridges or downstream pipelines are separate tools outside this repository.
3. **Fail-closed Privacy Mode boundary:** When a meeting is in Privacy Mode (`privacy_mode: true`), zero audio, transcript text, or notes leave the Mac — cloud STT and cloud LLM/CLI calls are disabled, AND all artifacts write solely to the Mac-only private store (never into the exportable folder, so external watchers cannot see or sync them).
4. **Permissive library reuse:** Build a lean app from scratch while reusing MIT/Apache-2.0/BSD Swift packages (`FluidInference/FluidAudio`, `argmaxinc/WhisperKit`, Core Audio tap patterns).

## 2. System Context

```mermaid
flowchart LR
  subgraph MAC["macOS App — Listen (Pure Swift / SwiftUI)"]
    CAL["Multi-Google OAuth + EventKit\n+ Call Auto-Detect"] --> CAP["Dual-Track Audio Tap\n+ On-Demand Screenshots"]
    CAP --> VAD["Silero VAD Gate"]
    VAD -->|"Standard Mode: Cloud"| CSTT["Pluggable Cloud STT\n(AssemblyAI / ElevenLabs / Deepgram / OpenAI)"]
    VAD -->|"Privacy Mode: Local ANE"| LSTT["FluidAudio Parakeet\n(CoreML ANE)"]
    CAP --> DIAR["Hybrid Diarizer + Voiceprint DB\n(Mic + Remote + Offline + Zoom AX hints)"]
    CAP --> PRIVATE["Mac-Only Private Store (Never Exported)\nraw audio/ (TTL) + voiceprints.sqlite + private-meetings/"]
    CSTT --> EXPORT["Exportable Meeting Folder (Standard Mode Only)\nlive.jsonl + manifest.json + meeting.md + screenshots/"]
    DIAR -->|"Standard Mode"| EXPORT
    LSTT --> PRIVATE
    DIAR -->|"Privacy Mode"| PRIVATE
    EXPORT --> UI["Apple-Clean SwiftUI Notes"]
    PRIVATE --> UI
    UI -->|"Standard Mode"| LLM["Local Codex CLI / Pluggable LLM\n(Enhance + Transcript Chat)"]
    UI -->|"Privacy Mode"| LOCALLLM["Local-Only Notes / Optional Local MLX"]
    HOTKEY["Global Hotkey"] --> DICT["System-Wide Dictation"]
  end
  EXPORT -.->|"Clean File Contract\n(Standard Mode Meetings Only)"| EXT["Optional External Sync / Automation"]
```

## 3. Component Boundaries

| Component | Owns | Does Not Own |
|---|---|---|
| **Capture Engine** | Dual-track audio (`CATapDescription` + mic, `SCStream` fallback), BT HFP/device-change recovery, crash-safe chunk flush, on-demand `SCScreenshotManager` perceptual-diff capture during screen shares | Transcription, UI rendering, cloud networking |
| **STT & VAD Pipeline** | Silero VAD gating, pluggable Cloud STT adapters (Standard Mode), Local ANE Privacy Mode (`FluidAudio` Parakeet / `WhisperKit`), live & final transcript assembly | Speaker enrollment UI, note generation |
| **Diarization & Voiceprint Store** | Online (`mic` + `system`, including shared local/remote devices) and offline room diarization, opportunistic Zoom `AXUIElement` hints, Mac-only `voiceprints.sqlite` multi-sample `WeSpeaker`/`CAM++` embeddings | Cloud upload of archived audio or voiceprints |
| **Calendar & Triggers** | Multi-account Google Calendar OAuth (Keychain tokens, incremental `syncToken` poll), optional `EventKit`, active-call detection, auto-start prompts | Audio capture internals |
| **Notes, AI & Dictation UI** | Apple-clean SwiftUI editor, note enhancement & transcript chat (local `codex` CLI or pluggable LLM in Standard Mode; local-only in Privacy Mode), global-hotkey system dictation, Settings (engine, Privacy Mode, audio TTL) | External vault/server sync |
| **Local File Contract** | Atomic emission of Standard Mode meetings (`live.jsonl`, `manifest.json`, `meeting.md`, `screenshots/`) to the export folder; routing Privacy Mode meetings exclusively to the Mac-only private store; TTL cleanup of raw audio | Transport to remote servers |

## 4. Storage Overview

```mermaid
erDiagram
  MEETING ||--o{ TURN : contains
  MEETING ||--o{ SCREENSHOT : captures
  MEETING ||--o| AUDIO_ARCHIVE : retains
  SPEAKER_PROFILE ||--|{ VOICE_EMBEDDING : has_samples
  SPEAKER_PROFILE ||--o{ TURN : labels

  MEETING {
    uuid id PK
    datetime started_at
    bool privacy_mode
    string stt_engine
    string status
  }
  TURN {
    int seq PK
    float start_sec
    float end_sec
    string track
    string speaker_label
  }
  SPEAKER_PROFILE {
    uuid id PK
    string display_name
    bool is_self
  }
  VOICE_EMBEDDING {
    uuid id PK
    string model_id
    blob vector_f32
    datetime created_at
  }
  AUDIO_ARCHIVE {
    uuid meeting_id PK
    string local_path
    datetime expires_at
  }
```

- **Exportable directory (Standard Mode only,** user-configurable local folder): `meetings/<id>/{manifest.json, live.jsonl, meeting.md, screenshots/}` — plain files readable by any external sync tool. Listen rejects any configured export path that overlaps or encloses the Mac-only private store.
- **Mac-only private store** (macOS `Application Support/Listen/`): raw audio archives (`audio/`, cleaned automatically by user-configured TTL), `voiceprints.sqlite`, and `private-meetings/<id>/` (all Privacy Mode transcripts, notes, and screenshots). Never placed in the export folder.

## 5. Key Risks & Pre-Build Validation

1. **RU+EN code-switching & diarization accuracy (Track A):** Benchmark AssemblyAI, OpenAI, Deepgram, ElevenLabs, and local ANE models on public RU+EN meetings, exact synthetic DER, and 1/3/5-sample cross-meeting voiceprint matching before locking defaults.
2. **Apple Silicon power & ANE residency (Track B):** Measure real hardware Watts and Joules/audio-hour for idle, VAD-gated cloud, local ANE burst (`FluidAudio`), and 5 s screenshot diffing; verify CoreML models stay on ANE rather than silently falling back to 15 W CPU.
3. **macOS Core Audio Tap reliability:** `CATapDescription` breaks on Bluetooth HFP sample-rate switches and idle output clocks unless hardened with C-function device/rate listeners, lock-free ring buffers, and `SCStream` fallback.
4. **Zoom speaker attribution fragility:** `AXUIElement` breaks in Speaker View, Screen Share, and minimized windows; treat Zoom AX solely as an opportunistic hint atop dual-track + acoustic diarization + voiceprints + calendar attendees.

## 6. Post-Spike Contract Gate

Before starting Milestone 1 implementation, four load-bearing invariants will be pinned in `docs/CONTRACTS.md` (<= 250 lines) from Track A/B empirical findings:
1. Fail-closed Privacy Mode kill-switches (STT, LLM/CLI, and physical `private-meetings/` isolation outside the export folder).
2. Exportable meeting folder contract (`live.jsonl`, `manifest.json`, `meeting.md`, `screenshots/`).
3. Audio capture state machine (`CATapDescription` <-> `SCStream` fallback, HFP switches, crash-safe flush).
4. Mac-only `voiceprints.sqlite` schema and raw-audio TTL retention rules.
