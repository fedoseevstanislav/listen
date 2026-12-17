import Foundation
import Testing
@testable import ListenCore

@Suite
struct LocalLoopbackLLMProviderTests {
    private struct Reply: Sendable {
        let body: String
        let status: Int

        init(_ body: String, status: Int = 200) {
            self.body = body
            self.status = status
        }
    }

    private actor Transport: HTTPTransport {
        private let replies: [Reply]
        private(set) var requests: [URLRequest] = []

        init(_ replies: [Reply] = []) { self.replies = replies }

        func send(_ request: URLRequest, uploadingFile file: URL?) throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            #expect(file == nil)
            let index = requests.count - 1
            try #require(replies.indices.contains(index))
            let reply = replies[index]
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: reply.status,
                                                       httpVersion: nil, headerFields: nil))
            return (Data(reply.body.utf8), response)
        }
    }

    @Test(arguments: [
        (500, 8_192), (30_000, 20_480), (92_000, 53_248), (130_000, 65_536), (210_000, 65_536),
    ])
    func recommendsContextForTranscriptSizes(characters: Int, expected: Int) {
        let prompt = String(repeating: "a", count: characters)
        #expect(LocalLoopbackLLMProvider.recommendedContextLength(forPrompt: prompt) == expected)
    }

    @Test
    func accountsForWordCountAndCustomContextLimit() {
        let wordHeavyPrompt = String(repeating: "я ", count: 10_000)
        #expect(LocalLoopbackLLMProvider.recommendedContextLength(forPrompt: wordHeavyPrompt) == 28_672)
        #expect(LocalLoopbackLLMProvider.recommendedContextLength(forPrompt: wordHeavyPrompt, maxContext: 12_500)
                == 12_500)
    }

    @Test
    func shortTitleTranscriptStaysUnchanged() {
        let transcript = "Opening remarks.\nClosing decisions."
        #expect(LocalLoopbackLLMProvider.titleTranscriptExcerpt(transcript) == transcript)
        #expect(LocalLoopbackLLMProvider.titleTranscriptExcerpt(transcript, maxCharacters: transcript.count)
                == transcript)
    }

    @Test
    func titleExcerptPreservesCyrillicWordsAtBothEnds() throws {
        let opening = String(repeating: "начало ", count: 3_000)
        let closing = String(repeating: "финал ", count: 1_000) + "решение"
        let excerpt = LocalLoopbackLLMProvider.titleTranscriptExcerpt(opening + "\nпропуск\n" + closing)
        let parts = excerpt.components(separatedBy: "\n...\n")
        try #require(parts.count == 2)
        #expect(parts[0].hasPrefix("начало "))
        #expect(parts[0].hasSuffix(" начало"))
        #expect(parts[1].hasPrefix("финал "))
        #expect(parts[1].hasSuffix(" решение"))
        #expect(!excerpt.contains("пропуск"))
        #expect(excerpt.count <= 16_000)
    }

    @Test
    func titleExcerptKeepsCombiningCharactersIntactWithoutWordBoundaries() {
        let letter = "и\u{0306}"
        let transcript = String(repeating: letter, count: 24)
        let excerpt = LocalLoopbackLLMProvider.titleTranscriptExcerpt(transcript, maxCharacters: 9)
        #expect(Array(excerpt.unicodeScalars) == Array("\(letter)\(letter)\(letter)\n...\n\(letter)".unicodeScalars))
    }

    @Test(arguments: [
        "http://127.0.0.1:11434/api/chat",
        "HTTPS://127.0.0.1/v1/chat/completions",
        "http://[::1]:11434/api/chat",
        "https://[::1]/v1/chat/completions",
    ])
    func acceptsLiteralLoopback(_ input: String) throws {
        let url = try #require(URL(string: input))
        #expect(try LoopbackEndpointValidator.validated(url) == url)
        #expect(LoopbackEndpointValidator.isLoopback(url))
    }

    @Test(arguments: [
        "http://localhost:11434/api/chat", "http://0.0.0.0/api/chat", "http://192.168.1.1/api/chat",
        "https://example.com/v1/chat/completions", "http://127.0.0.1.example.com/api/chat",
        "http://user@127.0.0.1/api/chat", "http://user:fixture@127.0.0.1/api/chat",
        "http://:fixture@[::1]/api/chat", "http://@127.0.0.1/api/chat",
        "http://127.0.0.1@example.com/api/chat", "http://[::ffff:127.0.0.1]/api/chat",
        "http://127.0.0.2/api/chat", "http://127.1/api/chat", "http://2130706433/api/chat",
        "http://%31%32%37.0.0.1/api/chat", "http:/api/chat", "ftp://127.0.0.1/api/chat", "file:///api/chat",
    ])
    func rejectsOtherEndpoints(_ input: String) throws {
        let url = try #require(URL(string: input))
        #expect(throws: LLMError.insecureEndpoint) { try LoopbackEndpointValidator.validated(url) }
        #expect(!LoopbackEndpointValidator.isLoopback(url))
    }

    @Test(arguments: ["https://example.com/", "http://127.0.0.1:11434/other"])
    func transportBlocksRedirects(_ destination: String) async throws {
        let transport = LoopbackHTTPTransport()
        let origin = LocalLoopbackLLMProvider.defaultEndpoint
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: origin)
        let response = try #require(HTTPURLResponse(url: origin, statusCode: 307, httpVersion: nil,
                                                   headerFields: ["Location": destination]))
        let request = URLRequest(url: try #require(URL(string: destination)))
        await confirmation { completed in
            transport.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) {
                redirectedRequest in
                #expect(redirectedRequest == nil)
                completed()
            }
        }
    }

    @Test
    func transportRejectsNonLoopbackBeforeSending() async throws {
        let url = try #require(URL(string: "https://example.com/v1/chat/completions"))
        let transport = LoopbackHTTPTransport()
        await #expect(throws: LLMError.insecureEndpoint) {
            try await transport.send(URLRequest(url: url), uploadingFile: nil)
        }
    }

    @Test
    func ollamaPayloadAndThinkingFallback() async throws {
        let transport = Transport([
            Reply(#"{"error":"This model does not support THINK"}"#, status: 400),
            Reply(#"{"message":{"content":" <ThInK>one\nline</tHink><think>two</think>\n- Decision recorded. "}}"#),
        ])
        let provider = LocalLoopbackLLMProvider(model: " qwen3.5:9b \n", transport: transport,
                                               enhanceTemplate: .standup, vocabularyTerms: ["Acme"])

        #expect(try await provider.enhanceNotes(rawNotes: "- Draft", transcript: "Decision", title: "Planning",
                                                privacyMode: false) == "- Decision recorded.")
        let requests = await transport.requests
        try #require(requests.count == 2)
        for request in requests {
            #expect(request.url == LocalLoopbackLLMProvider.defaultEndpoint)
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try payload(request)
            #expect(body["model"] as? String == "qwen3.5:9b")
            #expect(body["stream"] as? Bool == false)
            #expect(body["keep_alive"] as? String == "2m")
            let options = try #require(body["options"] as? [String: Any])
            #expect(options["temperature"] as? Double == 0.1)
            #expect(options["num_ctx"] as? Int == 8_192)
            #expect(body["temperature"] == nil)
            let messages = try #require(body["messages"] as? [[String: String]])
            try #require(messages.count == 1)
            #expect(messages[0]["role"] == "user")
            #expect(messages[0]["content"] == MeetingPromptText.enhance(
                notes: "- Draft", transcript: "Decision", title: "Planning", template: .standup, vocabulary: ["Acme"]
            ))
        }
        #expect(try payload(requests[0])["think"] as? Bool == false)
        #expect(try payload(requests[1])["think"] == nil)
    }

    @Test
    func ollamaTitleUsesTranscriptExcerptAndConfiguredContextLimit() async throws {
        let transport = Transport([Reply(#"{"message":{"content":"Release Planning Review"}}"#)])
        let provider = LocalLoopbackLLMProvider(maxContext: 10_000, transport: transport)
        let opening = String(repeating: "Opening remarks. ", count: 1_000)
        let closing = String(repeating: " Closing decisions.", count: 400)
        let transcript = opening + "\nExcluded middle.\n" + closing

        #expect(try await provider.suggestTitle(transcript: transcript, notes: "Draft", privacyMode: true)
                == "Release Planning Review")
        let request = try #require(await transport.requests.first)
        let body = try payload(request)
        let options = try #require(body["options"] as? [String: Any])
        #expect(options["num_ctx"] as? Int == 10_000)
        let messages = try #require(body["messages"] as? [[String: String]])
        let prompt = try #require(messages.first?["content"])
        let excerpt = LocalLoopbackLLMProvider.titleTranscriptExcerpt(transcript)
        #expect(prompt == MeetingPromptText.suggestTitle(transcript: excerpt, notes: "Draft"))
        #expect(prompt.contains("<transcript>\nOpening remarks."))
        #expect(prompt.contains("Closing decisions.\n</transcript>"))
        #expect(!prompt.contains("Excluded middle."))
    }

    @Test(arguments: [400, 503])
    func doesNotRetryUnrelatedErrors(status: Int) async {
        let transport = Transport([Reply(#"{"error":"Model unavailable"}"#, status: status)])
        let provider = LocalLoopbackLLMProvider(transport: transport)
        await #expect(throws: LLMError.httpStatus(status)) {
            try await provider.chat(question: "What changed?", history: [], transcript: "", notes: "",
                                    privacyMode: false)
        }
        #expect(await transport.requests.count == 1)
    }

    @Test
    func retriesThinkingRejectionOnlyOnce() async {
        let rejection = Reply(#"{"error":"Unknown field think"}"#, status: 400)
        let transport = Transport([rejection, rejection])
        let provider = LocalLoopbackLLMProvider(transport: transport)
        await #expect(throws: LLMError.httpStatus(400)) {
            try await provider.chat(question: "What changed?", history: [], transcript: "", notes: "",
                                    privacyMode: false)
        }
        #expect(await transport.requests.count == 2)
    }

    @Test
    func openAICompatiblePayloadAndThinkingRemoval() async throws {
        let endpoint = try #require(URL(string: "https://[::1]:8080/v1/chat/completions"))
        let transport = Transport([
            Reply(#"{"choices":[{"message":{"content":"<THINK>first\nsecond</THINK> Answer."}}]}"#),
        ])
        let provider = LocalLoopbackLLMProvider(model: " fixture ", endpoint: endpoint, temperature: 0.25,
                                               transport: transport, vocabularyTerms: ["Acme"])
        let history = [ChatMessage(role: .assistant, content: "Previous answer.")]

        #expect(try await provider.chat(question: "What changed?", history: history, transcript: "Decision",
                                       notes: "Draft", privacyMode: true) == "Answer.")
        let request = try #require(await transport.requests.first)
        #expect(request.url == endpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try payload(request)
        #expect(Set(body.keys) == ["model", "messages", "temperature"])
        #expect(body["model"] as? String == "fixture")
        #expect(body["temperature"] as? Double == 0.25)
        #expect(body["messages"] as? [[String: String]] == [[
            "role": "user",
            "content": MeetingPromptText.chat(question: "What changed?", history: history, transcript: "Decision",
                                              notes: "Draft", vocabulary: ["Acme"]),
        ]])
    }

    @Test(arguments: [#"{}"#, #"{"message":{"content":"  <think>reasoning</think>  "}}"#])
    func rejectsMissingOrThinkingOnlyResponses(body: String) async {
        let transport = Transport([Reply(body)])
        let provider = LocalLoopbackLLMProvider(transport: transport)
        await #expect(throws: LLMError.emptyResponse) {
            try await provider.enhanceNotes(rawNotes: "Draft", transcript: "Speech", title: "Planning",
                                            privacyMode: false)
        }
    }

    @Test
    func generationAndDiscoveryRejectBadConfigurationBeforeTransport() async throws {
        let transport = Transport()
        let endpoint = try #require(URL(string: "https://example.com/v1/chat/completions"))
        let provider = LocalLoopbackLLMProvider(endpoint: endpoint, transport: transport)
        let blankModel = LocalLoopbackLLMProvider(model: " \n ", transport: transport)

        await #expect(throws: LLMError.insecureEndpoint) {
            try await provider.suggestTitle(transcript: "Speech", notes: "", privacyMode: true)
        }
        await #expect(throws: LLMError.insecureEndpoint) {
            try await LocalLoopbackLLMProvider.listInstalledModels(endpoint: endpoint, transport: transport)
        }
        await #expect(throws: LLMError.emptyResponse) {
            try await blankModel.suggestTitle(transcript: "Speech", notes: "", privacyMode: true)
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test(arguments: ["fixture:cloud", "fixture:70b-CLOUD"])
    func privateGenerationRejectsCloudTagsBeforeTransport(model: String) async {
        let transport = Transport()
        let provider = LocalLoopbackLLMProvider(model: model, requireLocalWeights: true, transport: transport)
        await #expect(throws: LocalLoopbackLLMError.remoteModelBlocked) {
            try await provider.suggestTitle(transcript: "Speech", notes: "", privacyMode: true)
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test(arguments: ["remote_host", "remote_model"])
    func privateGenerationRejectsRemoteOllamaMetadata(field: String) async throws {
        let endpoint = try #require(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        let transport = Transport([Reply("{\"\(field)\":\"fixture\"}")])
        let provider = LocalLoopbackLLMProvider(model: "fixture", endpoint: endpoint, requireLocalWeights: true,
                                               transport: transport)
        await #expect(throws: LocalLoopbackLLMError.remoteModelBlocked) {
            try await provider.suggestTitle(transcript: "Speech", notes: "", privacyMode: true)
        }
        let requests = await transport.requests
        let request = try #require(requests.first)
        #expect(requests.count == 1)
        #expect(request.url?.absoluteString == "http://127.0.0.1:11434/api/show")
        #expect(request.httpMethod == "POST")
        let body = try payload(request)
        #expect(body["name"] as? String == "fixture")
        #expect(body.count == 1)
    }

    @Test
    func privateGenerationRejectsRemoteModelListedInTags() async throws {
        let endpoint = try #require(URL(string: "http://127.0.0.1:11434/api/generate"))
        let transport = Transport([
            Reply(#"{"model_info":{}}"#),
            Reply(#"{"models":[{"model":"fixture:latest","remote_model":"remote-fixture"}]}"#),
        ])
        let provider = LocalLoopbackLLMProvider(model: "library/fixture", endpoint: endpoint, requireLocalWeights: true,
                                               transport: transport)
        await #expect(throws: LocalLoopbackLLMError.remoteModelBlocked) {
            try await provider.suggestTitle(transcript: "Speech", notes: "", privacyMode: true)
        }
        #expect(await transport.requests.compactMap { $0.url?.path } == ["/api/show", "/api/tags"])
    }

    @Test(arguments: ["/api/chat", "/api/generate"])
    func privateGenerationAllowsLocalOllamaAndCachesVerification(path: String) async throws {
        let endpoint = try #require(URL(string: "http://127.0.0.1:11434\(path)"))
        let response = path == "/api/chat" ? Reply(#"{"message":{"content":"Local notes"}}"#)
                                           : Reply(#"{"response":"Local notes"}"#)
        let transport = Transport([
            Reply(#"{"remote_host":"","model_info":{}}"#),
            Reply(#"{"models":[{"name":"fixture:latest"},{"name":"other:latest","remote_model":"remote-fixture"}]}"#),
            response, response,
        ])
        let provider = LocalLoopbackLLMProvider(model: "fixture", endpoint: endpoint, requireLocalWeights: true,
                                               transport: transport)
        for _ in 0..<2 {
            #expect(try await provider.enhanceNotes(rawNotes: "Draft", transcript: "Speech", title: "Planning",
                                                   privacyMode: true) == "Local notes")
        }
        #expect(await transport.requests.compactMap { $0.url?.path } == ["/api/show", "/api/tags", path, path])
    }

    @Test(arguments: ["/v1/chat/completions", "/api/chat", "/api/generate"])
    func privateGenerationOnlyAllowsMissingMetadataForNonOllama(path: String) async throws {
        let endpoint = try #require(URL(string: "http://127.0.0.1:8080\(path)"))
        let openAI = path.hasPrefix("/v1/")
        let missing = Reply("Not found", status: 404)
        let completion = Reply(#"{"choices":[{"message":{"content":"Local notes"}}]}"#)
        let transport = Transport(openAI ? [missing, missing, completion] : [missing, missing])
        let provider = LocalLoopbackLLMProvider(model: "fixture", endpoint: endpoint, requireLocalWeights: true,
                                               transport: transport)
        if openAI {
            #expect(try await provider.enhanceNotes(rawNotes: "Draft", transcript: "Speech", title: "Planning",
                                                   privacyMode: true) == "Local notes")
        } else {
            await #expect(throws: LocalLoopbackLLMError.localWeightsUnverified) {
                try await provider.suggestTitle(transcript: "Speech", notes: "", privacyMode: true)
            }
        }
        #expect(await transport.requests.count == (openAI ? 3 : 2))
    }

    @Test
    func discoversOllamaModelsAtSameOrigin() async throws {
        let endpoint = try #require(URL(string: "http://127.0.0.1:12345/prefix/api/chat"))
        let transport = Transport([
            Reply(#"{"models":[{"name":"qwen3.5:9b"},{"name":"gemma4:26b"},{"name":"qwen3.5:9b"}]}"#),
        ])
        #expect(try await LocalLoopbackLLMProvider.listInstalledModels(endpoint: endpoint, transport: transport)
                == ["gemma4:26b", "qwen3.5:9b"])
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == "http://127.0.0.1:12345/api/tags")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
    }

    @Test
    func discoversOpenAIModelsAtSameOrigin() async throws {
        let endpoint = try #require(URL(string: "https://[::1]:8080/prefix/v1/chat/completions?fixture=1#fragment"))
        let transport = Transport([
            Reply(#"{"data":[{"id":"fixture-b"},{"id":"fixture-a"},{"id":"fixture-b"}]}"#),
        ])
        #expect(try await LocalLoopbackLLMProvider.listInstalledModels(endpoint: endpoint, transport: transport)
                == ["fixture-a", "fixture-b"])
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == "https://[::1]:8080/v1/models")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
    }

    @Test
    func dispatcherAllowsAllLocalGenerationInPrivacyMode() async throws {
        let transport = Transport([
            Reply(#"{"message":{"content":"- Capacity rose to 25."}}"#),
            Reply(#"{"message":{"content":"25."}}"#),
            Reply(#"{"message":{"content":"**Release Capacity Review**"}}"#),
        ])
        let dispatcher = LLMDispatcher(provider: LocalLoopbackLLMProvider(transport: transport))
        let transcript = "Speaker: Capacity rose to 25."

        #expect(!dispatcher.isCloud)
        #expect(dispatcher.supportsGeneration)
        #expect(try await dispatcher.enhanceNotes(rawNotes: "- Capacity", transcript: transcript, title: "Planning",
                                                  privacyMode: true) == "- Capacity rose to 25.")
        #expect(try await dispatcher.chat(question: "What is the capacity?", history: [], transcript: transcript,
                                          notes: "- Capacity", privacyMode: true) == "25.")
        #expect(try await dispatcher.suggestTitle(transcript: transcript, notes: "- Capacity", privacyMode: true)
                == "Release Capacity Review")
        #expect(await transport.requests.count == 3)
    }

    @Test(arguments: [false, true])
    func automaticTitleUsesLocalGeneration(privacyMode: Bool) async throws {
        let transport = Transport([Reply(#"{"message":{"content":"Release Capacity Review"}}"#)])
        let local = LLMDispatcher(provider: LocalLoopbackLLMProvider(transport: transport))
        let notesOnly = LLMDispatcher(provider: LocalNotesOnlyProvider())
        let meeting = MeetingManifest(id: MeetingID(), title: "Meeting", startedAt: Date(),
                                      privacyMode: privacyMode, captureMode: .offlineRoom, sttEngine: "fixture",
                                      participants: [], titleSource: .placeholder)
        let turns = [TranscriptTurn(startSec: 0, endSec: 2, track: .mic, speaker: "Speaker",
                                    speakerSource: .trackDefault, text: "Review release capacity.")]

        #expect(await MeetingTitleGenerator.automaticTitle(for: meeting, turns: turns, notes: "", dispatcher: local)
                == "Release Capacity Review")
        #expect(await transport.requests.count == 1)
        #expect(!notesOnly.supportsGeneration)
        #expect(await MeetingTitleGenerator.automaticTitle(for: meeting, turns: turns, notes: "",
                                                           dispatcher: notesOnly) == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func resolvesAllPrimaryEngineRoutes(privacyMode: Bool, privacyModeUsesLocalLLM: Bool) {
        let cloud: PrivacyAIRoute = if !privacyMode {
            .cloudPrimary
        } else {
            privacyModeUsesLocalLLM ? .localLoopback : .blockedCloud
        }
        let notesOnly: PrivacyAIRoute = privacyMode && privacyModeUsesLocalLLM ? .localLoopback : .localNotesOnly
        #expect(resolveAIRoute(primaryIsLocalOnly: false, primaryIsLocalLLM: false, privacyMode: privacyMode,
                               privacyModeUsesLocalLLM: privacyModeUsesLocalLLM) == cloud)
        #expect(resolveAIRoute(primaryIsLocalOnly: true, primaryIsLocalLLM: false, privacyMode: privacyMode,
                               privacyModeUsesLocalLLM: privacyModeUsesLocalLLM) == notesOnly)
        #expect(resolveAIRoute(primaryIsLocalOnly: false, primaryIsLocalLLM: true, privacyMode: privacyMode,
                               privacyModeUsesLocalLLM: privacyModeUsesLocalLLM) == .localLoopback)
    }

    private func payload(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
