# Listen — Load-Bearing System Contracts

- **Status:** Active baseline (post Track A & Track B empirical spikes, 2026-12-05).
- **Upstream:** [ARCHITECTURE.md](../ARCHITECTURE.md)
- **Scope:** Pins the 4 non-negotiable invariants that every milestone (`M1`–`M5`) must obey. UI layout, calendar OAuth screens, and note-prompt wording are intentionally out of scope here.

---

## 1. Fail-Closed Privacy Mode Boundary

Every meeting carries an immutable-by-default boolean `privacy_mode` chosen at creation (defaults to app setting `default_privacy_mode`, default `false`).

| Surface | Standard Mode (`privacy_mode: false`) | Privacy Mode (`privacy_mode: true`) |
|---|---|---|
| **Storage root** | User-configured Export Folder (`<export_root>/meetings/<meeting_id>/`) | Mac-only Private Store (`Application Support/Listen/private-meetings/<meeting_id>/`) — **never** written inside `<export_root>` |
| **STT engine** | Pluggable cloud default (`assemblyai-stt-3-7`) or selected cloud/local adapter | **Local on-device ANE only** (`FluidAudio Parakeet Ultra` default; `WhisperKit` optional). Cloud STT requests MUST fail closed (`PrivacyModeBlockedError`) before opening any socket. |
| **LLM enhance / chat** | Local `codex` CLI (cloud model) or configured LLM API / local MLX | **Cloud LLM/CLI strictly blocked** (`PrivacyModeBlockedError`); manual notes and optional local-only MLX/Ollama only. |
| **System dictation** | Uses the Dictation speech engine, with on-device Parakeet Ultra by default | Uses Parakeet Ultra with cached models and no cloud transcription. |
| **External sync visibility** | Readable by external tools via `<export_root>` | Physically absent from `<export_root>`. To export a Privacy Mode meeting later, the user must explicitly confirm **"Move out of Privacy Mode & Export"** in the UI, which copies sanitized artifacts into `<export_root>` and updates `privacy_mode: false`. |

**Path overlap invariant:** On startup and whenever the user changes `<export_root>`, Listen resolves symlinks (`realpath`) on both `<export_root>` and `Application Support/Listen/` and **rejects** any configuration where either resolved path equals or contains the other.

---

## 2. Exportable Meeting Folder Contract

Standard Mode meetings write to `<export_root>/meetings/<meeting_id>/` (UUID v4 lowercase). Privacy Mode meetings use the identical internal file layout strictly under `Application Support/Listen/private-meetings/<meeting_id>/`.

### 2.1 Files & Atomic Write Rules
1. **`manifest.json`** — rewritten atomically (`write temp file in same dir -> fsync -> rename`) on state or revision change:
   - Required fields: `schema_version` (`1`), `meeting_id` (UUID), `title` (string), `started_at` (RFC 3339 UTC), `ended_at` (RFC 3339 UTC or `null`), `privacy_mode` (`false` in `<export_root>`, `true` in `private-meetings/`), `status` (`recording` | `finalizing` | `final` | `failed`), `capture_mode` (`online_solo` | `online_shared_mic` | `offline_room`), `stt_engine` (string), `participants` (array of strings), `revision` (monotonic int starting at `1`, increments when the transcript, notes, or title change), `heartbeat_at` (RFC 3339 UTC).
   - The optional `title_source` field records `placeholder`, `calendar`, `manual`, or `automatic`. Automatic title generation only replaces a `placeholder`.
2. **`live.jsonl`** — append-only UTF-8 newline-delimited JSON, flushed after each event (never rewritten mid-meeting; finalized transcripts are written to `meeting.md`):
   - Common envelope: `{"seq": int, "ts": "RFC3339", "type": "..."}`
   - Event types:
     - `start`: `{"meeting_id", "title", "capture_mode", "stt_engine"}`
     - `turn`: `{"turn_id": string, "is_final": bool, "start_sec": float, "end_sec": float, "track": "mic"|"system"|"mixed", "speaker": string, "speaker_source": "track_default"|"diarizer"|"voiceprint"|"zoom_ax"|"manual", "text": string}`
     - `replace_turns`: `{"removed_turn_ids": [string], "turns": [turn], "transcription"?: true}`. Remove those IDs, then insert the supplied turns as one update. An inserted turn may reuse a removed ID.
     - `screenshot`: `{"path": "screenshots/shot_0001.png", "captured_at": "RFC3339", "dhash": "16-hex", "app_bundle": string}`
     - `end`: `{"ended_at": "RFC3339", "total_turns": int, "status": "final"|"failed"}`
     - `resume`: Starts a new recording segment after `end` in the same meeting. Earlier turns and screenshots remain in the journal.
   - A turn may include a meeting-local `speaker_cluster` and `words`, an array of `{"start_sec": float, "end_sec": float, "text": string}` with meeting-relative timestamps. Older turns may omit either field.
   - Transcription updates set `transcription` to `true`. Local updates revise each track's recent draft turns. Stop and crash recovery finalize the latest saved tail. Cloud updates append final turns as they advance through the audio once, favoring low-energy boundaries for live chunks.
   - Post-call speaker edits append amendments after `end`. They update existing turn IDs or replace existing turns with word-aligned pieces. The optional manifest field `speaker_revision_through` records the last amendment published to Markdown.
3. **`meeting.md`** — written atomically on meeting finalization, title changes, speaker re-labeling, and note updates. Live snapshots include finalized turns.
   - YAML frontmatter: `source: listen`, `document_id: '<uuid>'`, `title: '<current title>'`, `meeting_date: 'YYYY-MM-DD'`, `started_at: '<RFC3339>'`, `stt_engine: '<id>'`, `participants: [...]`, `privacy_mode: <bool>` (`false` in `<export_root>`, `true` in `private-meetings/`).
   - A title change replaces Markdown and manifest under the meeting lock. A temporary `.pending-title.json` records the update so Listen can complete an interrupted rename on reopen.
   - Body sections in fixed order: `## Notes` (optional user/enhanced notes), `## Screenshots` (optional relative Markdown image links), `## Transcript` followed by one coalesced paragraph per line formatted as `<Speaker Label>: <text>`.
4. **`screenshots/`** — PNG images (`shot_0001.png`, ...) saved **only** while an active screen share is detected and 64-bit perceptual dHash Hamming distance vs previous saved frame exceeds `dhash_threshold` (default `4`, sampled at `screenshot_interval_sec`, default `5`).

Raw audio files and `voiceprints.sqlite` MUST NEVER be created inside `<export_root>`.

---

## 3. Audio Capture State Machine

```mermaid
stateDiagram-v2
  [*] --> Idle
  Idle --> Armed: Calendar/Call Trigger
  Armed --> RecordingTap: Start Approved (Tap Ready)
  Armed --> RecordingSCKit: Start Approved (SCKit Fallback)
  Armed --> DegradedMicOnly: Start Approved (Tap Failed & No Screen TCC)
  Armed --> Idle: Prompt Dismissed / Timeout
  Idle --> RecordingTap: Manual Start (Tap Ready)
  Idle --> RecordingSCKit: Manual Start (Tap Failed & Screen TCC)
  Idle --> DegradedMicOnly: Manual Start (Tap Failed & No Screen TCC)
  RecordingTap --> ReconnectingTap: Device/HFP Rate Change or Silence Watchdog
  ReconnectingTap --> RecordingTap: Tap Rebuilt (<= 2 retries / 5s)
  ReconnectingTap --> RecordingSCKit: Tap Failed & Screen TCC Granted
  ReconnectingTap --> DegradedMicOnly: Tap Failed & No Screen TCC
  ReconnectingTap --> Finalizing: Stop / Mic Fatal Error
  RecordingSCKit --> RecordingTap: Tap Restored on Device Recovery
  RecordingSCKit --> DegradedMicOnly: SCStream Error / Screen TCC Revoked
  RecordingTap --> Finalizing: Stop / Mic Fatal Error
  RecordingSCKit --> Finalizing: Stop / Mic Fatal Error
  DegradedMicOnly --> Finalizing: Stop / Mic Fatal Error
  Finalizing --> Idle: Flush Audio + Write meeting.md (status=final)
  Finalizing --> Idle: Finalize or Capture Error (status=failed)
```

### Mandatory Reliability Rules
- **Crash recovery on relaunch:** On startup, any prior meeting whose `manifest.json` remained in `recording` or `finalizing` transitions through `Finalizing` to salvage flushed audio/transcript chunks (`status=final` if salvage succeeds, else `status=failed`).
- **Dual-track isolation:** Capture `mic` (`AVAudioEngine` input) and `system` (`AudioHardwareCreateProcessTap` / `CATapDescription` primary; display-wide `SCStream` fallback) as separate 16 kHz mono PCM streams (`mic.pcm` / `sys.pcm`) so local and remote audio remain separable.
- **Core Audio IOProc real-time safety:** The tap IOProc callback MUST NEVER allocate memory, take blocking Swift/Objective-C locks, perform disk I/O, or invoke Swift concurrency; copy samples into a pre-allocated lock-free SPSC ring buffer and drain on a dedicated audio-writer thread.
- **Device & Bluetooth HFP recovery:** Register C-function-pointer listeners (`AudioObjectAddPropertyListener`, not Swift block removal) on `kAudioHardwarePropertyDefaultOutputDevice` and `kAudioDevicePropertyNominalSampleRate`. Verify effective sample rate against host clock; on rate change or >= 5 s zero-buffer watchdog while system audio is active, transition to `ReconnectingTap` without interrupting `mic` capture.
- **Crash-safe audio flush:** Flush captured tracks to `Application Support/Listen/audio/<meeting_id>/` at least every `2.0 s` (WAV header or segmented `.m4a` chunks) so an app crash loses at most 2 seconds of audio.
- When recording is paused, capture callbacks drop new samples. The HUD freezes the recorded elapsed time, and new screenshot and live speaker passes wait for resume. The same meeting and audio tracks stay open.
- Continuing a completed meeting reopens it under its existing lock and clears its end time while keeping its privacy mode, notes, title, transcript, and screenshots. Listen appends at the published WAV boundary and aligns the new segment across tracks. If a track is shorter or its archive has expired, Listen uses silence up to the new segment's start time. Speech recognition processes only PCM from the new segment.
- Private continuation uses cached on-device models for speech recognition and speaker analysis. If required weights are missing, Listen keeps the audio available locally and skips the affected processing.
- **Track-to-speaker mapping:** In `online_solo`, `mic` defaults to `Me` (skipped by remote diarizer) while `system` runs acoustic diarization + voiceprints + optional Zoom `AXUIElement` hints. In `online_shared_mic`, BOTH `mic` and `system` run acoustic diarization + voiceprints. In `offline_room`, `mic` alone runs acoustic diarization + voiceprints.
- **Live speaker passes:** Listen checks for new transcript updates every 20 seconds through 15 minutes of recorded audio, every 60 seconds through 45 minutes, and every 120 seconds through 2 hours. Live analysis uses snapshots of the flushed WAV tracks. Stop cancels the live pass before speaker analysis runs on the closed archive.

---

## 4. Mac-Only Voiceprints Store & Raw Audio Retention

Stored strictly under `Application Support/Listen/voiceprints.sqlite` (SQLite WAL mode, `PRAGMA foreign_keys = ON`, file mode `0600`) and `Application Support/Listen/audio/`.

### 4.1 SQLite Schema (Canonical DDL)
- `speaker_profiles(id TEXT PRIMARY KEY, display_name TEXT NOT NULL, is_self INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)`
- `voice_embeddings(id TEXT PRIMARY KEY, profile_id TEXT NOT NULL REFERENCES speaker_profiles(id) ON DELETE CASCADE, model_id TEXT NOT NULL, dim INTEGER NOT NULL, vector_f32 BLOB NOT NULL, source_meeting_id TEXT, duration_sec REAL NOT NULL, created_at TEXT NOT NULL)`
- `audio_archives(meeting_id TEXT PRIMARY KEY, dir_path TEXT NOT NULL, bytes INTEGER NOT NULL, created_at TEXT NOT NULL, expires_at TEXT)` (`NULL` = retain forever)

### 4.2 Embedding Model & Matching Contract
- **Model:** `WeSpeaker` (`model_id = 'wespeaker-256'`, `dim = 256`, reusing `FluidAudio OfflineDiarizerManager` CoreML ANE with zero duplicate embedding models). Embeddings MUST be L2-normalized (`||v||_2 == 1.0`) before persistence.
- **Multi-sample scoring:** Score each profile with hybrid `0.5 * centroid_cosine + 0.5 * max_sample_cosine` across diverse clean samples (capped at 6 diverse samples/profile with automatic contamination guarding and pruning).
- **Auto-match threshold:** Default `voiceprint_match_threshold = 0.58` (configurable `0.35..0.75`). The winner needs a score margin of at least `0.07` over the runner-up, including runners-up below threshold, unless only the winner matches a calendar attendee. Automatic cluster matching requires `4.0 s` of speech. Manual enrollment requires `2.0 s`.
- **Incremental learning ("this is also Me / Name"):** Tagging a diarized cluster appends its normalized 256-d embedding row to `voice_embeddings` inside a transaction (rejecting cross-profile contaminated clusters and near-duplicates) and re-labels the current meeting's `meeting.md`. Deleting a sample or profile cascades cleanly and immediately recomputes affected scores.
- **Raw audio TTL sweeper:** Runs on app launch and every `6 hours` (low-priority background QoS); deletes any `audio_archives` directory whose `expires_at <= now` and removes its row. Retention setting defaults to `90 days` (`7`, `30`, `90`, `365`, or `forever`).

---

## 5. EARS Acceptance Criteria

1. `WHILE` `privacy_mode` is `true`, the system `SHALL` block all outbound Cloud STT and Cloud LLM/CLI calls with `PrivacyModeBlockedError` and write zero files inside `<export_root>`.
2. `WHEN` the app starts up or the user changes `<export_root>`, `IF` the `realpath`-resolved `<export_root>` (resolving symlinks) equals, contains, or resides inside `Application Support/Listen/`, `THEN` the system `SHALL` reject the path and retain the previous valid export path (or disable export until fixed).
3. `WHEN` a Standard Mode meeting emits transcript updates, the system `SHALL` append monotonically sequenced JSON lines to `live.jsonl` and update `manifest.json` atomically without exposing temporary files under the final filename.
4. `WHEN` a meeting finishes finalization, the system `SHALL` write `meeting.md` atomically containing valid YAML frontmatter (`document_id`, `meeting_date`, `participants`, `privacy_mode`) and a `## Transcript` section with `<Speaker>: <text>` lines.
5. `WHILE` an active screen share is detected, `WHEN` the 5 s capture timer fires, `IF` the 64-bit perceptual dHash Hamming distance from the previous saved screenshot exceeds `dhash_threshold` (default `4`), `THEN` the system `SHALL` save the PNG into `screenshots/` and append a `screenshot` event to `live.jsonl`; `WHILE` no screen share is active, the system `SHALL` capture zero screenshots.
6. `WHILE` the Core Audio tap IOProc executes, the system `SHALL` perform zero heap allocations, zero blocking locks, and zero disk I/O, copying frames solely into a pre-allocated lock-free SPSC ring buffer.
7. `IF` the default audio output device or Bluetooth HFP sample rate changes OR the silence watchdog observes `>= 5 s` of zero-buffers while system audio is active during `RecordingTap`, `THEN` the system `SHALL` keep `mic` recording uninterrupted and transition to `ReconnectingTap` to rebuild the tap (or fall back to `RecordingSCKit` / `DegradedMicOnly`) within `5 s`.
8. `WHILE` recording, the system `SHALL` flush audio chunks to `Application Support/Listen/audio/<meeting_id>/` at intervals `<= 2.0 s` and `SHALL` never write audio bytes into `<export_root>`.
9. `WHEN` transcribing in `online_solo`, the system `SHALL` label `mic` as `Me` and diarize `system`; in `online_shared_mic`, the system `SHALL` acoustically diarize and voiceprint-match both `mic` and `system`; in `offline_room`, the system `SHALL` acoustically diarize and voiceprint-match `mic`.
10. `WHEN` a user assigns a diarized speaker cluster (`>= 2.0 s` speech) to a profile, the system `SHALL` persist its L2-normalized `wespeaker-256` embedding to `voiceprints.sqlite` (guarded against cross-profile contamination and near-duplicates) and score future probes using hybrid `0.5 * centroid_cosine + 0.5 * max_sample_cosine` against `voiceprint_match_threshold` (default `0.58`, margin `0.07`).
11. `WHEN` a user deletes a voice sample or a speaker profile, the system `SHALL` remove the sample (or cascade-delete the profile's `voice_embeddings` rows) inside a transaction and immediately recompute affected centroids.
12. `WHEN` the TTL sweeper runs, `IF` `audio_archives.expires_at IS NOT NULL` and `expires_at <= now`, `THEN` the system `SHALL` delete the expired audio directory and its `audio_archives` row while preserving `meeting.md` and `screenshots/`; `IF` `expires_at IS NULL` (`forever`), `THEN` the system `SHALL` retain the audio directory indefinitely.

---

## 6. Performance & Responsiveness Budgets (`P1`–`P6`)

Every substantive change is verified against six measurable efficiency and responsiveness budgets:

- **P1 — CPU, Wakeups & Power Draw:**
  - Idle: `<= 0.1%` CPU, `0.0` `top` Power impact, `<= 25 mW` package draw, `<= 0.5` wakeups/sec.
  - Active cloud-STT recording: `<= 3%` avg CPU, `<= 15` `top` Power, `<= 1.0 W` avg / `<= 2.5 W` max power draw, `<= 15` wakeups/sec.
  - Active local Privacy Mode (Parakeet + Diarizer on ANE): `<= 1.5 W` avg / `<= 6.0 W` max burst draw, returning to idle floor within `<= 180 s`.
  - Core Audio IOProc: `0` heap allocations, `0` blocking locks, `0` syscalls.
- **P2 — RAM (Idle, Drift & Peak):**
  - Idle physical footprint `<= 80 MB` after ML idle eviction (`<= 180 s`), with `<= +15 MB` drift across 5 consecutive meetings.
  - Peak physical footprint `<= 350 MB` on 2+ hour cloud-STT meetings (`<= 900 MB` in local Privacy Mode).
  - Bounded LRU caches for open meetings/documents; streaming/chunked audio reads (never load multi-hour WAVs whole into RAM).
- **P3 — GPU & ANE:**
  - `0%` GPU active time while idle; `<= 1%` GPU during recording (`0%` when window is hidden).
  - `IOAccelerator + IOSurface <= 20 MB` idle with `0` monotonic growth across sessions.
  - Local ML pinned to `cpuAndNeuralEngine` (`0` Metal GPU fallback).
- **P4 — SSD Write Amplification & Storage:**
  - Active recording disk writes `<= 1.05x` raw PCM (in-memory cloud upload, zero per-chunk temp `.wav` churn); total lifecycle writes `<= 1.25x` raw PCM.
  - Archived audio target `<= 45 MB/hr` dual-track (`<= 5 GB` per 90d when compressed archival is enabled); logs capped `<= 2 MB` each.
- **P5 — UI Responsiveness (`@MainActor` & Frame Pacing):**
  - `@MainActor` work `<= 8 ms` p95 / `<= 16 ms` p99 on live turn arrival, window resize drag, and speaker relabel.
  - 20k-word meeting switch `<= 30 ms` cached / `<= 100 ms` uncached.
  - 20k-word transcript scroll: `0` dropped frames (`< 16.6 ms` p99) and `0` SwiftUI body evaluations per scroll tick.
  - Recording redraws: `<= 1` SwiftUI body evaluation/sec (Core Animation meters, isolated leaf hover states).
  - Static rule: `0` synchronous disk I/O, `0` `O(N)` text/bleed/Markdown/regex transforms, and `0` `CallDetector` probes on `@MainActor`.
- **P6 — Simplicity & Zero Quality Regression:**
  - `100%` unit and contract test pass; `0` dropped `>= 35`-word speech blocks; `0%` speaker false positives; `>= 95%` known-speaker recall.
  - `0` new third-party dependencies without explicit approval; `<= 8` idle threads; explicit max count or TTL on every new cache; `>= 20%` measured win required to justify optimization complexity.
- **Calibration Rule:** If real-world measurement on target Apple Silicon hardware shows a threshold is tighter than macOS/hardware physics allow without hurting quality or adding bloat, recalibrate that threshold explicitly with measured evidence rather than gaming it.
