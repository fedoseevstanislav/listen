# Listen

Listen is a native macOS meeting recorder, transcriber, and notes app built in Swift and SwiftUI for low idle power use.

- **Dual-track capture & speaker diarization:** Records microphone and system audio on separate tracks, combining track separation, on-device acoustic diarization, and local CAM++ voiceprints. Automatically separates multiple speakers sharing a Mac microphone during in-person room discussions, with a one-click live or post-meeting **Shared mic** toggle.
- **Pluggable speech-to-text:** Transcribe in Standard Mode with **AssemblyAI** or run **Parakeet Ultra** fully on-device on the Apple Neural Engine. **Privacy Mode** keeps all audio, transcripts, and notes local.
- **AI notes & transcript chat:** Enhance notes or ask questions against the transcript using **Local AI (Ollama / LM Studio)**, **Codex CLI**, or any **OpenAI-compatible API** (or use **Local notes only** with zero AI calls).
- **Floating pill, screen-share capture & dictation:** Compact floating recording pill with hover Pause/Resume and Stop controls, automatic call start/end detection (Zoom, Google Meet, Teams, FaceTime, Telemost, etc.), perceptual-diff screen-share screenshots, Apple/Google Calendar prompts, and a global system-wide dictation shortcut.

## Build and install

Requirements:
- Apple Silicon Mac running **macOS 15 or later**
- **Swift 6.2 or later** (macOS Command Line Tools are sufficient; install with `xcode-select --install`)

Build the release `.app` bundle from the repository root, move it to `/Applications/`, and launch it:

```sh
./scripts/build-app.sh
cp -R dist/Listen.app /Applications/
open -a /Applications/Listen.app
```

By default `build-app.sh` signs the bundle ad hoc. Useful flags:
- `--output /Applications/Listen.app` — install directly to a target path
- `--sign <SHA-1 fingerprint | ->` — sign with a persistent 40-character SHA-1 Code Signing certificate fingerprint (from Keychain Access) so macOS preserves Accessibility and Screen Recording permissions across rebuilds, or `-` for ad hoc signing
- `--debug` — faster debug build

Run tests and CLI help:

```sh
swift test
swift run ListenCLI --help
```

## Setup guide

Open **Settings** from the Listen workspace dock or menu bar icon (`⌘,`).

### 1. Speech to Text (AssemblyAI or On-Device Parakeet Ultra)

Go to **Settings → Engines → Speech Engine**:

- **Parakeet Ultra (On-Device Apple Neural Engine — default, free & offline):**
  1. **Parakeet Ultra** is the default for both meetings (**Settings → Engines → Speech Engine**) and dictation (**Settings → Dictation**), and is always used in **Privacy Mode**.
  2. **Model installation is automatic:** On the first Standard-mode meeting, Listen downloads and caches the CoreML Parakeet ASR and CAM++ speaker diarization weights automatically via `FluidAudio` (no Python or manual setup required); a Standard-mode dictation run caches Parakeet ASR weights.
  3. **Tip for offline / Privacy Mode:** Run a Standard-mode Parakeet meeting with at least a few seconds of diarized speech while online so both Parakeet ASR and CAM++ diarization weights are cached on disk; Privacy Mode strictly requires pre-cached weights and blocks cloud transcription and cloud AI requests (verified loopback `127.0.0.1` / `[::1]` AI requests are permitted when **Use Local AI in Privacy Mode** is enabled).

- **AssemblyAI (Optional Cloud STT):**
  1. Create an API key at [assemblyai.com](https://www.assemblyai.com/).
  2. Set **Speech to Text** to **AssemblyAI**.
  3. Choose **AssemblyAI Languages** (`Auto`, `English & Russian`, `English only`, or `Custom` comma-separated codes such as `en, ru`).
  4. Paste your key into **AssemblyAI API Key** and click **Save AssemblyAI Key** (stored securely in macOS Keychain).
  - For `ListenCLI` in Standard Mode, export `ASSEMBLYAI_API_KEY` in your shell environment.

### 2. AI Notes & Transcript Chat (Ollama / Local AI, Codex CLI, or OpenAI-Compatible API)

Go to **Settings → Engines → Notes & Chat**:

- **Local AI (Ollama / LM Studio — runs strictly on `127.0.0.1` / `[::1]`):**
  1. Install Ollama and pull a local model (default is `qwen3.5:9b`, or use any model you prefer such as `llama3.1:8b` or `gemma3:12b`):
     ```sh
     brew install ollama
     ollama serve
     ollama pull qwen3.5:9b
     ```
  2. In **Settings → Engines → Notes & Chat**, select **Local AI (This Mac Only)** — or keep another engine for Standard Mode and enable **Use Local AI in Privacy Mode**.
  3. Under **Local AI (This Mac Only)**, keep **API Endpoint URL** at `http://127.0.0.1:11434/api/chat` (default for Ollama; loopback OpenAI-compatible servers such as LM Studio on `127.0.0.1` also work).
  4. Click **Refresh** and choose your model from **Installed Models** (or type the model name into **Model**).

- **Codex CLI:**
  1. Select **Codex CLI** in **Notes & Chat**.
  2. Sign in to Codex (`codex login`, or use the CLI bundled with ChatGPT in `/Applications`).
  3. Leave **Codex Executable** blank for automatic discovery, and optionally set **Model** and **Reasoning Effort**.

- **Custom AI API (OpenAI-Compatible):**
  1. Select **Custom AI API (OpenAI-Compatible)**.
  2. Enter your HTTPS **API Endpoint URL** (chat completions endpoint), **Model**, and **Custom AI API Key**, then click **Save API Key** (stored in macOS Keychain).

- **Off (Manual Notes Only):** Keeps manual Markdown notes for standard meetings without invoking an AI provider (if **Use Local AI in Privacy Mode** is enabled, private meetings still route to Local AI).

### 3. Recording, Speakers & Room Mode

- Start from **Record** in the workspace dock (or the arrow beside it for **Record Private Meeting**).
- **In-person room discussions:** Meetings started when no conference call is active automatically separate multiple speakers on the MacBook microphone. You can also toggle **Shared mic** / **Mic: Me only** right in the meeting header or via **⋯ → Multiple Speakers on Mic** (works both live and retroactively on past meetings with saved audio).
- **People & Voiceprints:** Click any speaker name in a transcript to assign or create a person, or open **Settings → General → Manage People…** to rename, merge profiles, and manage saved voice samples.

### 4. Global Dictation & Calendars

- **Dictation:** Go to **Settings → Dictation**, turn on **Enable Global Shortcut**, record a shortcut (Smart mode: tap to latch hands-free, hold for push-to-talk), and grant **Accessibility** access.
- **Calendars:** Go to **Settings → Calendars** and enable **Read Apple Calendar** (recommended — reads Google, iCloud, and Exchange calendars already in macOS System Settings → Internet Accounts), or expand **Advanced: Direct Google Calendar (OAuth)** to connect Google accounts directly.
- **Export Folder:** Configure where standard meetings are saved under **Settings → General → Meetings Folder**.

### Permissions

Grant each macOS permission when you use the corresponding feature; unused features stay off.

| Permission | Used for |
| --- | --- |
| Microphone | Recording the microphone track and dictation |
| System Audio Capture | Recording the system track in online meetings |
| Screen Recording | Taking screen-share screenshots and fallback system audio capture |
| Calendar | Reading Apple Calendar events for recording prompts |
| Accessibility | Pasting dictated text, single-modifier shortcuts, and optional Zoom speaker hints |

## Privacy and files

**Privacy Mode** transcribes on-device with cached Parakeet weights and blocks cloud transcription and cloud AI notes or chat (including Codex CLI). If **Use Local AI in Privacy Mode** is enabled, notes and chat run exclusively against a verified loopback (`127.0.0.1` / `[::1]`) server. Private meetings stay in Listen’s internal application support folder, outside the Meetings Folder.

Standard meetings write `manifest.json`, `live.jsonl`, `meeting.md`, and any `screenshots/` under `meetings/<id>/` in the Meetings Folder. Raw audio and voiceprints stay in Listen’s private application support store in both modes, and raw audio follows the configured retention TTL. See the [architecture overview](ARCHITECTURE.md) and [file and privacy contracts](docs/CONTRACTS.md).

### Automation & Lifecycle Events

For Standard Mode meetings only (`privacy_mode == false`, `status == "final"`), Listen posts a macOS `DistributedNotificationCenter` notification named `org.listen.app.meetingLifecycle` after durable disk writes complete (`manifest.json` and `meeting.md` are already in place).

- `object`: meeting UUID string
- `userInfo`: `schemaVersion` (`1`), `kind` (`"finalized"`, `"titled"`, or `"updated"`), `meetingID`, `status` (`"final"`), `revision`, `timestamp` (ISO-8601), and optional `titleSource`
- **Privacy guarantee:** Privacy Mode meetings never emit system-wide notifications, and no transcript text, notes, or raw titles are placed in the broadcast payload. External sync tools can subscribe to `org.listen.app.meetingLifecycle` and read finalized files directly from the configured Meetings Folder.

## License

[MIT](LICENSE)
