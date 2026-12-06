import Foundation
import Testing
@testable import ListenCore

@Suite
struct LLMProviderTests {
    private actor Runner: ProcessRunner {
        struct Call: Sendable {
            let arguments: [String]
            let prompt: String
        }
        private(set) var calls: [Call] = []
        let reply: String

        init(reply: String = "") { self.reply = reply }

        func run(executable: URL, arguments: [String], stdin: Data) -> ProcessOutput {
            calls.append(Call(arguments: arguments, prompt: String(decoding: stdin, as: UTF8.self)))
            return ProcessOutput(stdout: Data(reply.utf8), status: 0)
        }
    }

    private actor Transport: HTTPTransport {
        private(set) var requests: [URLRequest] = []
        private let reply: String
        private let statusCode: Int

        init(reply: String = "Recorded decision.", statusCode: Int = 200) {
            self.reply = reply
            self.statusCode = statusCode
        }

        func send(_ request: URLRequest, uploadingFile file: URL?) throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: statusCode,
                                                       httpVersion: nil, headerFields: nil))
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": reply]]]])
            return (data, response)
        }
    }

    @Test
    func privacyBlocksCloudBeforeAnyProcessOrTransport() async throws {
        let runner = Runner()
        let transport = Transport()
        let cloud: [any LLMProvider] = [
            CodexCLIProvider(executable: .temporaryDirectory.appendingPathComponent("codex"), runner: runner),
            OpenAICompatibleLLMProvider(apiKey: "fixture", model: "fixture", transport: transport),
        ]
        for provider in cloud {
            let dispatcher = LLMDispatcher(provider: provider)
            await #expect(throws: PrivacyModeBlockedError.self) {
                try await dispatcher.enhanceNotes(rawNotes: "Draft", transcript: "Speech", title: "Meeting",
                                                  privacyMode: true)
            }
            await #expect(throws: PrivacyModeBlockedError.self) {
                try await dispatcher.chat(question: "What changed?", history: [], transcript: "Speech",
                                          notes: "Draft", privacyMode: true)
            }
            await #expect(throws: PrivacyModeBlockedError.self) {
                try await dispatcher.suggestTitle(transcript: "Speech", notes: "Draft", privacyMode: true)
            }
            await #expect(throws: PrivacyModeBlockedError.self) {
                try await provider.suggestTitle(transcript: "Speech", notes: "Draft", privacyMode: true)
            }
        }
        #expect(await runner.calls.isEmpty)
        #expect(await transport.requests.isEmpty)
    }

    @Test
    func cloudTitleProvidersReturnCleanTitle() async throws {
        let runner = Runner(reply: ####"{"type":"item.completed","item":{"type":"agent_message","text":"### **\"Release\nPlanning Review\"**"}}"####)
        let transport = Transport(reply: "\n### **“Release\nPlanning Review”**\n")
        let codex = CodexCLIProvider(executable: .temporaryDirectory.appendingPathComponent("codex"), runner: runner)
        let compatible = OpenAICompatibleLLMProvider(apiKey: "fixture", model: "fixture", transport: transport)
        #expect(try await codex.suggestTitle(transcript: "Speech", notes: "Draft", privacyMode: false)
                == "Release Planning Review")
        #expect(try await compatible.suggestTitle(transcript: "Speech", notes: "Draft", privacyMode: false)
                == "Release Planning Review")
        let call = try #require(await runner.calls.first)
        #expect(call.prompt.contains("3–6 word meeting title"))
        #expect(call.prompt.contains("in the dominant spoken language of the transcript"))
        #expect(call.prompt.contains("match English if spoken in English, or the primary spoken language if technical terms are in another language"))
        #expect(call.prompt.contains("<notes>\nDraft\n</notes>"))
        #expect(call.prompt.contains("<transcript>\nSpeech\n</transcript>"))
        #expect(await transport.requests.count == 1)
    }

    @Test(arguments: [false, true])
    func cloudAutoTitleRequiresAStandardPlaceholder(privacyMode: Bool) async throws {
        let transport = Transport(reply: "Release Planning Review")
        let dispatcher = LLMDispatcher(provider: OpenAICompatibleLLMProvider(
            apiKey: "fixture", model: "fixture", transport: transport
        ))
        let turns = [TranscriptTurn(startSec: 0, endSec: 2, track: .mic, speaker: "Me",
                                    speakerSource: .trackDefault, text: "review the release schedule.")]
        let sources: [MeetingTitleSource?] = [.calendar, .manual, .automatic, nil, .placeholder]
        for source in sources {
            let meeting = MeetingManifest(id: MeetingID(), title: "Meeting · 13:21", startedAt: Date(),
                privacyMode: privacyMode, captureMode: .offlineRoom, sttEngine: "fixture", participants: [],
                titleSource: source)
            let title = await MeetingTitleGenerator.automaticTitle(for: meeting, turns: turns, notes: "Draft",
                                                                   dispatcher: dispatcher)
            if source == .placeholder {
                #expect(title == (privacyMode ? nil : "Release Planning Review"))
            } else {
                #expect(title == nil)
            }
        }
        #expect(await transport.requests.count == (privacyMode ? 0 : 1))
    }

    @Test(arguments: [200, 503])
    func autoTitleFallsBackOnEmptyReplyOrCloudError(statusCode: Int) async {
        let transport = Transport(reply: "## ** \n", statusCode: statusCode)
        let dispatcher = LLMDispatcher(provider: OpenAICompatibleLLMProvider(
            apiKey: "fixture", model: "fixture", transport: transport
        ))
        let meeting = MeetingManifest(id: MeetingID(), title: "Meeting · 13:21", startedAt: Date(),
            privacyMode: false, captureMode: .offlineRoom, sttEngine: "fixture", participants: [],
            titleSource: .placeholder)
        let turns = [TranscriptTurn(startSec: 0, endSec: 2, track: .mic, speaker: "Me",
                                    speakerSource: .trackDefault, text: "Well, review the release schedule.")]
        #expect(await MeetingTitleGenerator.automaticTitle(for: meeting, turns: turns, notes: "",
            dispatcher: dispatcher) == nil)
        #expect(await transport.requests.count == 1)
        #expect(await MeetingTitleGenerator.automaticTitle(for: meeting, turns: turns, notes: "",
            dispatcher: nil) == nil)
    }

    @Test
    func codexSearchesChatGPTBundledCLIDirectory() {
        #expect(CodexCLIProvider.defaultSearchDirectories.contains(
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin"
        ))
    }

    @Test
    func codexUsesReadOnlyStdinAndReturnsLastAgentMessage() async throws {
        let runner = Runner(reply: """
            {"type":"thread.started"}
            {"type":"item.completed","item":{"type":"command_execution","text":"process output"}}
            {"type":"item.completed","item":{"type":"agent_message","text":"Interim"}}
            {"type":"item.completed","item":{"type":"agent_message","text":"- Ada owns the draft."}}
            {"type":"turn.completed"}
            """)
        let dispatcher = LLMDispatcher(provider: CodexCLIProvider(
            executable: .temporaryDirectory.appendingPathComponent("codex"), runner: runner
        ))
        let enhanced = try await dispatcher.enhanceNotes(rawNotes: "- Draft", transcript: "Ada: I own the draft.",
                                                         title: "Planning", privacyMode: false)
        let answer = try await dispatcher.chat(question: "Who owns it?", history: [
            ChatMessage(role: .user, content: "What was discussed?"),
            ChatMessage(role: .assistant, content: "A draft."),
        ], transcript: "Ada: I own the draft.", notes: "- Draft", privacyMode: false)
        #expect(enhanced == "- Ada owns the draft.")
        #expect(answer == enhanced)

        let calls = await runner.calls
        try #require(calls.count == 2)
        #expect(calls.allSatisfy { $0.arguments.last == "-" && $0.arguments.contains("read-only")
            && $0.arguments.contains("--json") && $0.arguments.contains("--ephemeral")
            && $0.arguments.contains("--ignore-user-config") && $0.arguments.contains("--ignore-rules") })
        for call in calls {
            #expect(!call.arguments.contains("-m"))
            #expect(!call.arguments.contains { $0.hasPrefix("model_reasoning_effort=") })
            let options = Array(zip(call.arguments, call.arguments.dropFirst()))
            for feature in ["shell_tool", "unified_exec", "apps", "sleep_tool"] {
                #expect(options.contains { $0.0 == "--disable" && $0.1 == feature })
            }
            for config in ["agents.enabled=false", "mcp_servers={}"] {
                #expect(options.contains { $0.0 == "-c" && $0.1 == config })
            }
        }
        #expect(calls.allSatisfy { !$0.arguments.contains(where: { $0.contains("Ada") }) })
        #expect(calls[0].prompt.contains("bullet structure"))
        #expect(calls[0].prompt.contains("ordering, and intent"))
        #expect(calls[0].prompt.contains("Write in the language of the user's notes when substantial"))
        #expect(calls[0].prompt.contains("spoken language of the transcript when notes are sparse"))
        #expect(calls[0].prompt.contains("facts, numbers, dates, and named owners"))
        #expect(calls[0].prompt.contains(#"Use plain Markdown without LaTeX math syntax (use -> instead of \rightarrow)."#))
        #expect(calls[0].prompt.contains("<title>\nPlanning\n</title>"))
        #expect(calls[0].prompt.contains("<notes>\n- Draft\n</notes>"))
        #expect(calls[0].prompt.contains("<transcript>\nAda: I own the draft.\n</transcript>"))
        #expect(calls[1].prompt.contains("user: What was discussed?\nassistant: A draft."))
        #expect(calls[1].prompt.contains("Reply in the same language as the user's question."))
        #expect(calls[1].prompt.contains("Answer every part of the question."))
        #expect(calls[1].prompt.contains("<question>\nWho owns it?\n</question>"))
    }

    @Test(arguments: ["none", "minimal", "low", "medium", "high", "xhigh", "max"])
    func codexPassesTrimmedModelAndReasoningEffort(effort: String) async throws {
        let runner = Runner(reply: #"{"type":"item.completed","item":{"type":"agent_message","text":"Release Planning Review"}}"#)
        let provider = CodexCLIProvider(executable: .temporaryDirectory.appendingPathComponent("codex"),
                                        model: " fixture-model\n", reasoningEffort: "\t\(effort) ", runner: runner)
        _ = try await provider.suggestTitle(transcript: "Speech", notes: "", privacyMode: false)

        let call = try #require(await runner.calls.first)
        #expect(Array(call.arguments.suffix(6)) == [
            "-m", "fixture-model", "-c", "model_reasoning_effort=\(effort)", "--json", "-",
        ])
        #expect(call.arguments.contains("--ignore-user-config"))
        #expect(call.arguments.contains("--ignore-rules"))
    }

    @Test(arguments: ["", " \n\t ", "--sandbox", "high --sandbox", "high\nfeature=true", "extreme"])
    func codexOmitsWhitespaceModelAndInvalidEffort(effort: String) async throws {
        let runner = Runner(reply: #"{"type":"item.completed","item":{"type":"agent_message","text":"Release Planning Review"}}"#)
        let provider = CodexCLIProvider(executable: .temporaryDirectory.appendingPathComponent("codex"),
                                        model: " \t\n", reasoningEffort: effort, runner: runner)
        _ = try await provider.suggestTitle(transcript: "Speech", notes: "", privacyMode: false)

        let call = try #require(await runner.calls.first)
        #expect(!call.arguments.contains("-m"))
        #expect(!call.arguments.contains { $0.hasPrefix("model_reasoning_effort=") })
    }

    @Test
    func foundationRunnerTimesOutAndBoundsStdout() async throws {
        let start = ContinuousClock.now
        let runner = FoundationProcessRunner(timeout: 0.15)
        await #expect(throws: LLMError.processTimedOut) {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["8"], stdin: Data())
        }
        #expect(start.duration(to: .now) < .seconds(3))

        let normalRunner = FoundationProcessRunner(timeout: 5)
        let input = Data(repeating: 65, count: 2_097_152)
        let result = try await normalRunner.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], stdin: input)
        #expect(result.status == 0)
        #expect(result.stdout == input)

        await #expect(throws: LLMError.processOutputLimit) {
            try await normalRunner.run(executable: URL(fileURLWithPath: "/usr/bin/yes"), arguments: [], stdin: Data())
        }
    }

    @Test
    func timeoutKillsGroupWhenExitedLeaderLeavesDescendantHoldingStdout() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        _ = try fixture.make()
        let heartbeat = fixture.root.appendingPathComponent("heartbeat")
        let script = """
            (trap '' TERM; while :; do printf . >> "$1" || exit; /bin/sleep 0.02; done) &
            exit 0
            """
        let runner = FoundationProcessRunner(timeout: 0.5)
        await #expect(throws: LLMError.processTimedOut) {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                 arguments: ["-c", script, "fixture", heartbeat.path], stdin: Data())
        }
        let final = try Data(contentsOf: heartbeat)
        #expect(!final.isEmpty)
        try await Task.sleep(for: .milliseconds(150))
        #expect(try Data(contentsOf: heartbeat) == final)
    }

    @Test
    func compatibleChatAndLocalNotesWorkOffline() async throws {
        let transport = Transport()
        let cloud = LLMDispatcher(provider: OpenAICompatibleLLMProvider(
            apiKey: "fixture", model: "fixture-model", transport: transport
        ))
        let answer = try await cloud.chat(question: "What changed?", history: [], transcript: "Decision",
                                          notes: "Draft", privacyMode: false)
        #expect(answer == "Recorded decision.")
        let requests = await transport.requests
        let request = try #require(requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "fixture-model")

        let local = LLMDispatcher(provider: LocalNotesOnlyProvider())
        #expect(!local.isCloud)
        #expect(try await local.enhanceNotes(rawNotes: "- Draft", transcript: "Decision",
                                             title: "Planning", privacyMode: true) == "- Draft")
        await #expect(throws: LLMError.localChatUnavailable) {
            try await local.chat(question: "What changed?", history: [], transcript: "", notes: "", privacyMode: true)
        }
    }
}
