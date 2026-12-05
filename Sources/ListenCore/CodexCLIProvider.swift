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
    public static let stdoutLimit = 2_097_152
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 120) {
        self.timeout = timeout.isFinite && timeout > 0 ? timeout : 120
    }

    public func run(executable: URL, arguments: [String], stdin: Data) async throws -> ProcessOutput {
        let worker = Task.detached(priority: .utility) {
            try Self.runProcess(executable: executable, arguments: arguments, stdin: stdin, timeout: timeout)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func runProcess(executable: URL, arguments: [String], stdin: Data,
                                   timeout: TimeInterval) throws -> ProcessOutput {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw DurableFile.error()
        }
        try process.run()
        defer {
            try? writer.close()
            try? reader.close()
            if process.isRunning {
                process.terminate()
                let grace = ContinuousClock.now.advanced(by: .milliseconds(200))
                while process.isRunning && ContinuousClock.now < grace {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var descriptors = [
            pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0),
            pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0),
        ]
        var stdout = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var sent = 0
        var writeError: POSIXError?
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw LLMError.processTimedOut }
            if descriptors[0].fd != -1 && (sent == stdin.count || writeError != nil) {
                try writer.close()
                descriptors[0].fd = -1
            }
            if descriptors[1].fd == -1 && !process.isRunning { break }
            let ready = descriptors.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), 25) }
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { throw DurableFile.error() }
            if descriptors[1].revents != 0, descriptors[1].fd != -1 {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(descriptors[1].fd, bytes.baseAddress!, bytes.count)
                }
                if count > 0 {
                    guard count <= stdoutLimit - stdout.count else { throw LLMError.processOutputLimit }
                    stdout.append(contentsOf: buffer.prefix(count))
                } else if count == 0 {
                    descriptors[1].fd = -1
                } else if errno != EINTR && errno != EAGAIN {
                    throw DurableFile.error()
                }
            }
            if descriptors[0].revents != 0, descriptors[0].fd != -1 {
                let count = stdin.withUnsafeBytes { bytes in
                    Darwin.write(descriptors[0].fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                }
                if count > 0 {
                    sent += count
                } else if count < 0, errno != EINTR && errno != EAGAIN {
                    writeError = DurableFile.error()
                }
            }
        }
        if process.terminationStatus == 0, let writeError { throw writeError }
        return ProcessOutput(stdout: stdout, status: process.terminationStatus)
    }
}

public struct CodexCLIProvider: LLMProvider {
    public let id = "codex-cli"
    public let isCloud = true
    private let executable: URL?
    private let runner: any ProcessRunner

    public init(executable: URL? = nil, timeout: TimeInterval = 120, runner: (any ProcessRunner)? = nil) {
        self.executable = executable
        self.runner = runner ?? FoundationProcessRunner(timeout: timeout)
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
            "--ephemeral", "--ignore-user-config", "--ignore-rules",
            "-c", "agents.enabled=false", "-c", "mcp_servers={}",
            "--disable", "shell_tool", "--disable", "unified_exec", "--disable", "apps", "--disable", "sleep_tool",
            "--json", "-",
        ], stdin: Data(prompt.utf8))
        try Task.checkCancellation()
        guard result.stdout.count <= FoundationProcessRunner.stdoutLimit else { throw LLMError.processOutputLimit }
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
