# Listen

Listen records meetings, transcribes them, and keeps your notes in a native macOS menu bar app. It’s built in Swift and SwiftUI for low idle power use.

- Record microphone and system audio on separate tracks. Listen combines track separation, acoustic diarization, and local CAM++ voiceprints to identify speakers.
- Transcribe with AssemblyAI or run Parakeet Ultra on the Apple Neural Engine. Choose **Start Privacy** for a local-only meeting.
- Capture screen-share screenshots when a perceptual comparison detects a change. Enhance your notes or ask questions about the transcript using Codex CLI or an OpenAI-compatible API in Standard Mode.
- Get recording prompts from multiple Google Calendar accounts and Apple Calendar via EventKit. Use **Dictate** to insert speech into the active app, or enable a global shortcut in Settings.

## Build and install

You’ll need an Apple Silicon Mac running macOS 15 or later and Swift 6.2 or later. The macOS Command Line Tools are sufficient. If needed, install them with `xcode-select --install`.

From the repository root, build the app, move `dist/Listen.app` to `/Applications/`, and open it. The script builds a release bundle and signs it ad hoc by default. Use `--debug`, `--output <path.app>`, or `--sign <identity>` to change those settings.

```sh
./scripts/build-app.sh
swift test
```

For command-line transcription, storage checks, or a short capture test, run `swift run ListenCLI --help`.

## Use Listen

1. Open **Settings → Engines & Codex** from the Listen menu bar icon. Choose **AssemblyAI** and save your API key, or choose **Parakeet Ultra** for on-device transcription. The first local run may download model weights.
2. For AI notes and chat, select **Codex CLI** and sign in to Codex separately, or select **OpenAI-compatible API** and enter your chat completions endpoint, model, and API key. Choose **Local notes only** to keep manual notes without an AI provider.
3. Choose **Start Standard** or **Start Privacy** in the menu bar, then **Stop Recording** when you finish. Choose **Open Listen** to read the transcript and edit notes.
4. To dictate, focus a text field and choose **Dictate** in the menu. For a shortcut, turn on **Settings → Dictation → Enable Global Hotkey**. The hotkey starts disabled, leaving Option–Space available for its usual macOS behavior.

For recording prompts, connect Google accounts or enable **Read Apple Calendar** under **Settings → Calendars**. Set the location for standard meetings in **Settings → Export & Privacy**.

### Permissions

Grant each macOS permission when you use the corresponding feature. You can leave the others off.

| Permission | Used for |
| --- | --- |
| Microphone | Recording the microphone track and dictation |
| System Audio Capture | Recording the system track in online meetings |
| Screen Recording | Taking screen-share screenshots and fallback system audio capture |
| Calendar | Reading Apple Calendar events for recording prompts |
| Accessibility | Pasting dictated text and reading optional Zoom speaker hints |

## Privacy and files

**Privacy Mode** transcribes on-device and blocks cloud transcription and AI notes or chat, including calls through Codex CLI. If local transcription is unavailable, Listen keeps the session private. Private meetings stay in Listen’s local application support folder, outside the Export Folder.

Standard meetings write `manifest.json`, `live.jsonl`, `meeting.md`, and any `screenshots/` under `meetings/<id>/` in the Export Folder. Raw audio and voiceprints stay in the private store in both modes. Raw audio follows the retention setting. See the [architecture overview](ARCHITECTURE.md) and [file and privacy contracts](docs/CONTRACTS.md).

## License

[MIT](LICENSE)
