# Listen

Listen records meetings, transcribes them, and keeps your notes in a native macOS app with a workspace window and menu bar recording controls. It’s built in Swift and SwiftUI for low idle power use.

- Record microphone and system audio on separate tracks. Listen combines track separation, acoustic diarization, and local CAM++ voiceprints to identify speakers.
- Transcribe with AssemblyAI or run Parakeet Ultra on the Apple Neural Engine. Private recordings stay local.
- Capture screen-share screenshots when a perceptual comparison detects a change. Enhance your notes or ask questions about the transcript using Codex CLI or an OpenAI-compatible API in Standard Mode.
- Get recording prompts from multiple Google Calendar accounts and Apple Calendar via EventKit. Use the global dictation shortcut to insert speech into the active app.

## Build and install

You’ll need an Apple Silicon Mac running macOS 15 or later and Swift 6.2 or later. The macOS Command Line Tools are sufficient. If needed, install them with `xcode-select --install`.

From the repository root, build the app, move `dist/Listen.app` to `/Applications/`, and open it. The script builds a release bundle and signs it ad hoc by default. Use `--debug`, `--output <path.app>`, or `--sign <identity>` to change those settings.

```sh
./scripts/build-app.sh
swift test
```

For command-line transcription, storage checks, or a short capture test, run `swift run ListenCLI --help`.

## Use Listen

1. Open **Settings → Engines** from the Listen menu bar icon. Choose **AssemblyAI** and save your API key, or choose **Parakeet Ultra** for on-device transcription. The first local run may download model weights.
2. For AI notes and chat, select **Codex CLI** and sign in to Codex. Listen can use the CLI bundled with ChatGPT in `/Applications`. If you use an **OpenAI-compatible API**, enter your chat completions endpoint, model, and API key. Choose **Local notes only** to keep manual notes without an AI provider.
3. Start from **Record** in the workspace dock and stop from the recording controls. The arrow beside **Record** offers **Record Private Meeting**. If **Default to Privacy Mode** is enabled in Settings, the main button reads **Private** and its menu offers **Record Standard Meeting**.
4. In **Settings → Dictation**, enable the global shortcut, choose a shortcut and behavior, and grant Accessibility access. Focus a text field in the app you want to type into, then use your shortcut. Dictation shortcuts start disabled.

For recording prompts, connect Google accounts or enable **Read Apple Calendar** under **Settings → Calendars**. Set the location for standard meetings under **Settings → General → Export Folder**.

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
