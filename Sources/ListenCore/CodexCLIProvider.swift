import Darwin
import Foundation

public struct ProcessOutput: Sendable {
    public let stdout: Data
    public let status: Int32

    public init(stdout: Data, status: Int32) {
        self.stdout = stdout
        self.status = status
    }
}

public protocol ProcessRunner: Sendable {
    func run(executable: URL, arguments: [String], stdin: Data) async throws -> ProcessOutput
}

public struct FoundationProcessRunner: ProcessRunner {
    public init() {}

    public func run(executable: URL, arguments: [String], stdin: Data) async throws -> ProcessOutput {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let inputWriter = input.fileHandleForWriting
            guard fcntl(inputWriter.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw DurableFile.error()
            }
            try process.run()

            // Drain stdout while filling stdin so neither pipe can block the other.
            let reader = Task.detached(priority: .utility) {
                try output.fileHandleForReading.readToEnd() ?? Data()
            }
            var writeError: (any Error)?
            do { try inputWriter.write(contentsOf: stdin) } catch { writeError = error }
            try? inputWriter.close()
            let stdout = try await reader.value
            process.waitUntilExit()
            if process.terminationStatus == 0, let writeError { throw writeError }
            return ProcessOutput(stdout: stdout, status: process.terminationStatus)
        }.value
    }
}

public struct CodexCLIProvider: LLMProvider {
    public let id = "codex-cli"
    public let isCloud = true
    private let executable: URL?
    private let runner: any ProcessRunner

    public init(executable: URL? = nil, runner: any ProcessRunner = FoundationProcessRunner()) {
        self.executable = executable
        self.runner = runner
    }

    public static func discoverExecutable(
        path: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) -> URL? {
        let directories = path.split(separator: ":").map(String.init) + [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/Applications/ChatGPT.app/Contents/Resources",
        ]
        return directories.filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("codex")
        }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func enhanceNotes(rawNotes: String, transcript: String, title: String,
                             privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.enhance(notes: rawNotes, transcript: transcript, title: title),
                           privacyMode: privacyMode)
    }

    public func chat(question: String, history: [ChatMessage], transcript: String, notes: String,
                     privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.chat(question: question, history: history,
                                                  transcript: transcript, notes: notes),
                           privacyMode: privacyMode)
    }

    private func complete(_ prompt: String, privacyMode: Bool) async throws -> String {
        try PrivacyGuard.assertCloudAllowed(privacyMode: privacyMode, operation: "LLM:\(id)")
        try Task.checkCancellation()
        guard let executable = executable ?? Self.discoverExecutable() else { throw LLMError.executableNotFound }
        let result = try await runner.run(executable: executable, arguments: [
            "--ask-for-approval", "never", "exec", "--sandbox", "read-only", "--skip-git-repo-check",
            "--ephemeral", "--ignore-user-config", "--ignore-rules", "--json", "-",
        ], stdin: Data(prompt.utf8))
        try Task.checkCancellation()
        guard result.status == 0 else { throw LLMError.processFailed(result.status) }
        let response = result.stdout.split(separator: 10).compactMap { line -> String? in
            guard let event = try? JSONDecoder().decode(Event.self, from: Data(line)),
                  event.type == "item.completed", event.item?.type == "agent_message" else { return nil }
            return event.item?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.last { !$0.isEmpty }
        guard let response else { throw LLMError.emptyResponse }
        return response
    }

    private struct Event: Decodable {
        struct Item: Decodable {
            let type: String
            let text: String?
        }
        let type: String
        let item: Item?
    }
}
