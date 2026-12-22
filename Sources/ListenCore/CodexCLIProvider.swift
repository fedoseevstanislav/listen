import Darwin
import Dispatch
import Foundation
import Synchronization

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
    private static let queue = DispatchQueue(label: "Listen Codex process I/O", qos: .utility,
                                             attributes: .concurrent)
    private final class Cancellation: Sendable {
        let requested = Atomic<Bool>(false)

        func check() throws {
            if requested.load(ordering: .acquiring) { throw CancellationError() }
        }
    }

    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 120) {
        self.timeout = timeout.isFinite && timeout > 0 ? timeout : 120
    }

    public func run(executable: URL, arguments: [String], stdin: Data) async throws -> ProcessOutput {
        let cancellation = Cancellation()
        let result: ProcessOutput = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.queue.async {
                    continuation.resume(with: Result {
                        try Self.runProcess(executable: executable, arguments: arguments, stdin: stdin,
                                            timeout: timeout, cancellation: cancellation)
                    })
                }
            }
        } onCancel: {
            cancellation.requested.store(true, ordering: .releasing)
        }
        try Task.checkCancellation()
        return result
    }

    private static func runProcess(executable: URL, arguments: [String], stdin: Data,
                                   timeout: TimeInterval, cancellation: Cancellation) throws -> ProcessOutput {
        dispatchPrecondition(condition: .onQueue(queue))
        try cancellation.check()
        let input = Pipe()
        let output = Pipe()
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw DurableFile.error()
        }
        try cancellation.check()
        let pid = try spawn(executable: executable, arguments: arguments,
                            input: input.fileHandleForReading.fileDescriptor,
                            output: output.fileHandleForWriting.fileDescriptor)
        var reaped = false
        defer {
            if !reaped {
                // The leader may have exited while its descendants still hold stdout open.
                // Keep its PID reserved until after signaling the group.
                killpg(pid, SIGKILL)
                while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            }
        }
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()

        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var descriptors = [
            pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0),
            pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0),
        ]
        var stdout = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var sent = 0
        var writeError: POSIXError?
        var waitStatus: Int32 = 0
        while true {
            try cancellation.check()
            guard ContinuousClock.now < deadline else { throw LLMError.processTimedOut }
            if descriptors[0].fd != -1 && (sent == stdin.count || writeError != nil) {
                try writer.close()
                descriptors[0].fd = -1
            }
            if descriptors[1].fd == -1 {
                let waited = waitpid(pid, &waitStatus, WNOHANG)
                if waited == pid {
                    reaped = true
                    break
                }
                if waited < 0 && errno != EINTR {
                    if errno == ECHILD { reaped = true }
                    throw DurableFile.error()
                }
            }
            let ready = descriptors.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), 150) }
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
        let signal = waitStatus & 0x7f
        let status = signal == 0 ? (waitStatus >> 8) & 0xff : signal
        if status == 0, let writeError { throw writeError }
        return ProcessOutput(stdout: stdout, status: status)
    }

    private static func spawn(executable: URL, arguments: [String], input: Int32, output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO))
        try check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))
        let directory = FileManager.default.temporaryDirectory.path
        if #available(macOS 26, *) {
            try check(posix_spawn_file_actions_addchdir(&actions, directory))
        } else {
            try check(posix_spawn_file_actions_addchdir_np(&actions, directory))
        }

        let path = executable.path
        let command = [path] + arguments
        guard executable.isFileURL, !command.contains(where: { $0.utf8.contains(0) }) else {
            throw POSIXError(.EINVAL)
        }
        var argv = command.map { strdup($0) }
        defer { for entry in argv { free(entry) } }
        guard argv.allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
        argv.append(nil)

        let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        var envp = environment.map { strdup($0) }
        defer { for entry in envp { free(entry) } }
        guard envp.allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
        envp.append(nil)

        var pid: pid_t = 0
        try check(posix_spawn(&pid, path, &actions, &attributes, &argv, &envp))
        return pid
    }

    private static func check(_ code: Int32) throws {
        if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }
}

public struct CodexCLIProvider: LLMProvider {
    public let id = "codex-cli"
    public let isCloud = true
    private let executable: URL?
    private let model: String
    private let reasoningEffort: String?
    private let runner: any ProcessRunner

    private let enhanceTemplate: EnhanceTemplate
    private let vocabularyTerms: [String]

    public init(executable: URL? = nil, timeout: TimeInterval = 120, model: String? = nil,
                reasoningEffort: String? = nil, runner: (any ProcessRunner)? = nil,
                enhanceTemplate: EnhanceTemplate = .auto, vocabularyTerms: [String] = []) {
        self.enhanceTemplate = enhanceTemplate
        self.vocabularyTerms = vocabularyTerms
        self.executable = executable
        self.model = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effort = reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reasoningEffort = effort.flatMap {
            ["none", "minimal", "low", "medium", "high", "xhigh", "max"].contains($0) ? $0 : nil
        }
        self.runner = runner ?? FoundationProcessRunner(timeout: timeout)
    }

    static let defaultSearchDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/Applications/ChatGPT.app/Contents/Resources",
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin",
    ]

    public static func discoverExecutable(
        path: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) -> URL? {
        let directories = path.split(separator: ":").map(String.init) + defaultSearchDirectories
        return directories.filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("codex")
        }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func enhanceNotes(rawNotes: String, transcript: String, title: String,
                             privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.enhance(notes: rawNotes, transcript: transcript, title: title,
                                                     template: enhanceTemplate, vocabulary: vocabularyTerms),
                           privacyMode: privacyMode)
    }

    public func chat(question: String, history: [ChatMessage], transcript: String, notes: String,
                     privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.chat(question: question, history: history,
                                                  transcript: transcript, notes: notes, vocabulary: vocabularyTerms),
                           privacyMode: privacyMode)
    }

    public func suggestTitle(transcript: String, notes: String, privacyMode: Bool) async throws -> String {
        let response = try await complete(MeetingPromptText.suggestTitle(transcript: transcript, notes: notes),
                                          privacyMode: privacyMode)
        return try MeetingTitleGenerator.cleanCloudTitle(response)
    }

    public func polishDictation(text: String, vocabulary: [String], privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.polishDictation(text: text, vocabulary: vocabulary), privacyMode: privacyMode)
    }

    private func complete(_ prompt: String, privacyMode: Bool) async throws -> String {
        try PrivacyGuard.assertCloudAllowed(privacyMode: privacyMode, operation: "LLM:\(id)")
        try Task.checkCancellation()
        guard let executable = executable ?? Self.discoverExecutable() else { throw LLMError.executableNotFound }
        var arguments = [
            "--ask-for-approval", "never", "exec", "--sandbox", "read-only", "--skip-git-repo-check",
            "--ephemeral", "--ignore-user-config", "--ignore-rules",
            "-c", "agents.enabled=false", "-c", "mcp_servers={}",
            "--disable", "shell_tool", "--disable", "unified_exec", "--disable", "apps", "--disable", "sleep_tool",
        ]
        if !model.isEmpty { arguments += ["-m", model] }
        if let reasoningEffort { arguments += ["-c", "model_reasoning_effort=\(reasoningEffort)"] }
        arguments += ["--json", "-"]
        let result = try await runner.run(executable: executable, arguments: arguments, stdin: Data(prompt.utf8))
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
