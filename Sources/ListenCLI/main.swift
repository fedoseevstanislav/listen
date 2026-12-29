import Darwin
import Foundation
import ListenCore
import ListenLocalANE

private let usage = """
Usage:
  ListenCLI transcribe-file --wav <path> --mode <standard|privacy> --export-root <dir> --private-root <dir> [--title <title>]
  ListenCLI check-paths --export-root <dir> [--private-root <dir>]
  ListenCLI capture-smoke [--export-root <dir>] [--private-root <dir>] [--seconds <duration>]

Standard transcription reads ASSEMBLYAI_API_KEY from the environment.
The first local transcription may download model weights.
"""

private enum CLIError: Error, CustomStringConvertible {
    case usage
    case missingAPIKey
    case missingWAV
    case emptyMicrophone

    var description: String {
        switch self {
        case .usage: "Invalid command or arguments."
        case .missingAPIKey: "Set ASSEMBLYAI_API_KEY for Standard Mode transcription."
        case .missingWAV: "The WAV file could not be read."
        case .emptyMicrophone: "The microphone archive contains no captured samples."
        }
    }
}

private struct Options {
    let values: [String: String]

    init(_ arguments: ArraySlice<String>, allowed: Set<String>) throws {
        var values: [String: String] = [:]
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let key = arguments[index]
            index += 1
            guard allowed.contains(key), values[key] == nil, index < arguments.endIndex,
                  !arguments[index].isEmpty else { throw CLIError.usage }
            values[key] = arguments[index]
            index += 1
        }
        self.values = values
    }

    func paths(defaultExport: URL? = nil) throws -> StoragePaths {
        let export = values["--export-root"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let privateRoot = values["--private-root"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard let export = export ?? defaultExport else { throw CLIError.usage }
        return try StoragePaths(exportRoot: export, privateRoot: privateRoot ?? StoragePaths.defaultPrivateRoot)
    }
}

private func transcribe(_ options: Options) async throws {
    guard let input = options.values["--wav"], options.values["--private-root"] != nil,
          let mode = options.values["--mode"], ["standard", "privacy"].contains(mode) else {
        throw CLIError.usage
    }
    let paths = try options.paths()
    let wav = URL(fileURLWithPath: input)
    guard FileManager.default.isReadableFile(atPath: wav.path) else { throw CLIError.missingWAV }
    let privacy = mode == "privacy"
    let store = MeetingStore(paths: paths, onLifecycleEvent: DistributedMeetingEventPublisher.publish)
    try await store.recoverInterruptedMeetings(privateOnly: privacy)
    let provider: any STTProvider
    if privacy {
        provider = try await FluidAudioParakeetProvider()
    } else {
        try PrivacyGuard.assertCloudAllowed(privacyMode: privacy)
        guard let key = ProcessInfo.processInfo.environment["ASSEMBLYAI_API_KEY"], !key.isEmpty else {
            throw CLIError.missingAPIKey
        }
        provider = AssemblyAIProvider(apiKey: key)
    }

    let captureMode = CaptureMode.offlineRoom
    let meeting = try await store.startMeeting(
        title: options.values["--title"] ?? wav.deletingPathExtension().lastPathComponent,
        captureMode: captureMode, sttEngine: provider.id, privacyMode: privacy
    )
    do {
        let result = try await STTDispatcher(provider: provider).transcribe(
            wavURL: wav, captureMode: captureMode, privacyMode: privacy
        )
        try await store.recordSpeechModel(result.speechModelUsed, for: meeting.meetingID)
        for turn in result.turns { try await store.appendTurn(turn, to: meeting.meetingID) }
        try await store.finalizeMeeting(meeting.meetingID)
        print("\(meeting.meetingID) final (\(result.turns.count) turns)")
    } catch {
        _ = try? await store.finalizeMeeting(meeting.meetingID, status: .failed)
        throw error
    }
}

private func captureSmoke(_ options: Options) async throws {
    let paths = try options.paths(defaultExport: .temporaryDirectory.appendingPathComponent(
        "listen-smoke-export-\(UUID().uuidString)", isDirectory: true
    ))
    guard let seconds = Double(options.values["--seconds"] ?? "5"), seconds > 0, seconds <= 600 else {
        throw CLIError.usage
    }
    let engine = AudioCaptureEngine(paths: paths)
    let id = MeetingID()
    try await engine.start(id: id)
    let initialState = await engine.machine.state
    do {
        try await Task.sleep(for: .seconds(seconds))
        let lastState = await engine.machine.state
        try await engine.stop()
        let directory = paths.audioDirectory(id: id)
        let mic = directory.appendingPathComponent(WavChunkWriter.Track.mic.rawValue)
        let system = directory.appendingPathComponent(WavChunkWriter.Track.system.rawValue)
        let micBytes = try mic.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let systemBytes = try system.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard micBytes > 44 else { throw CLIError.emptyMicrophone }
        print("\(id) \(initialState) → \(lastState), mic: \(micBytes - 44) PCM bytes, system: \(max(0, systemBytes - 44)) PCM bytes")
    } catch {
        _ = try? await engine.stop()
        throw error
    }
}

private func run(_ arguments: [String]) async throws {
    let common: Set<String> = ["--export-root", "--private-root"]
    guard let command = arguments.first else { throw CLIError.usage }
    let tail = arguments.dropFirst()
    switch command {
    case "transcribe-file":
        try await transcribe(Options(tail, allowed: common.union(["--wav", "--mode", "--title"])))
    case "check-paths":
        _ = try Options(tail, allowed: common).paths()
        print("Storage roots are disjoint.")
    case "capture-smoke":
        try await captureSmoke(Options(tail, allowed: common.union(["--seconds"])))
    case "--help", "-h", "help":
        guard tail.isEmpty else { throw CLIError.usage }
        print(usage)
    default:
        throw CLIError.usage
    }
}

do {
    try await run(Array(CommandLine.arguments.dropFirst()))
} catch {
    let message: String
    if let error = error as? CLIError {
        message = error.description + "\n" + usage
    } else {
        message = String(describing: error)
    }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}
