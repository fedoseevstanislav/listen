import Foundation

public enum LoopbackEndpointValidator {
    public static func validated(_ url: URL) throws -> URL {
        let hosts = ["127.0.0.1", "::1", "[::1]"]
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              url.user == nil, url.password == nil,
              let encodedHost = components.percentEncodedHost, hosts.contains(encodedHost),
              let host = url.host, hosts.contains(host) else {
            throw LLMError.insecureEndpoint
        }
        return url
    }

    public static func isLoopback(_ url: URL) -> Bool { (try? validated(url)) != nil }
}

public final class LoopbackHTTPTransport: NSObject, HTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    public override init() { super.init() }

    public func send(_ request: URLRequest, uploadingFile file: URL?) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw LLMError.insecureEndpoint }
        _ = try LoopbackEndpointValidator.validated(url)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 300
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response): (Data, URLResponse)
        if let file {
            (data, response) = try await session.upload(for: request, fromFile: file)
        } else {
            (data, response) = try await session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum LocalLoopbackLLMError: LocalizedError, Equatable, Sendable {
    case remoteModelBlocked
    case localWeightsUnverified

    public var errorDescription: String? {
        switch self {
        case .remoteModelBlocked: "Privacy Mode blocks cloud-backed Ollama models. Choose a model with local weights."
        case .localWeightsUnverified: "Listen could not verify the Ollama model's local weights."
        }
    }
}

public struct LocalLoopbackLLMProvider: LLMProvider {
    public let id = "local-loopback"
    public let isCloud = false
    public let supportsGeneration = true
    public static let defaultEndpoint = URL(string: "http://127.0.0.1:11434/api/chat")!
    public static let defaultModel = "qwen3.5:9b"

    private let model: String
    private let endpoint: URL
    private let temperature: Double
    private let keepAlive: String
    private let maxContext: Int
    private let transport: any HTTPTransport
    private let localWeights: LocalWeightsCheck?

    private let enhanceTemplate: EnhanceTemplate
    private let vocabularyTerms: [String]

    public init(model: String = defaultModel, endpoint: URL = defaultEndpoint, temperature: Double = 0.1,
                keepAlive: String = "2m", maxContext: Int = 65_536, requireLocalWeights: Bool = false,
                transport: any HTTPTransport = LoopbackHTTPTransport(),
                enhanceTemplate: EnhanceTemplate = .auto, vocabularyTerms: [String] = []) {
        self.enhanceTemplate = enhanceTemplate
        self.vocabularyTerms = vocabularyTerms
        self.model = model
        self.endpoint = endpoint
        self.temperature = temperature
        self.keepAlive = keepAlive
        self.maxContext = maxContext
        self.transport = transport
        localWeights = requireLocalWeights ? LocalWeightsCheck() : nil
    }

    public func enhanceNotes(rawNotes: String, transcript: String, title: String,
                             privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.enhance(notes: rawNotes, transcript: transcript, title: title,
                                                     template: enhanceTemplate, vocabulary: vocabularyTerms))
    }

    public func chat(question: String, history: [ChatMessage], transcript: String, notes: String,
                     privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.chat(question: question, history: history, transcript: transcript,
                                                  notes: notes, vocabulary: vocabularyTerms))
    }

    public func suggestTitle(transcript: String, notes: String, privacyMode: Bool) async throws -> String {
        let excerpt = Self.titleTranscriptExcerpt(transcript)
        let response = try await complete(MeetingPromptText.suggestTitle(transcript: excerpt, notes: notes))
        return try MeetingTitleGenerator.cleanCloudTitle(response)
    }

    public func polishDictation(text: String, vocabulary: [String], privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.polishDictation(text: text, vocabulary: vocabulary), privacyMode: privacyMode)
    }

    public static func recommendedContextLength(forPrompt prompt: String, maxContext: Int = 65_536) -> Int {
        let blockSize = 4_096
        let minimumContext = 8_192
        let wordCount = prompt.split(whereSeparator: \.isWhitespace).count
        let estimatedTokens = max(prompt.count / 2, Int(Double(wordCount) * 2.2))
        let tokensWithHeadroom = estimatedTokens + blockSize
        let rounded = (tokensWithHeadroom + blockSize - 1) / blockSize * blockSize
        return max(minimumContext, min(maxContext, rounded))
    }

    public static func titleTranscriptExcerpt(_ transcript: String, maxCharacters: Int = 16_000) -> String {
        guard transcript.count > maxCharacters else { return transcript }
        let separator = "\n...\n"
        // Very small limits cannot hold both ends and the separator.
        guard maxCharacters >= separator.count + 2 else {
            return String(transcript.prefix(max(0, maxCharacters)))
        }
        let tailLength = max(1, maxCharacters / 4 - separator.count)
        var head = transcript.prefix(maxCharacters - separator.count - tailLength)
        var tail = transcript.suffix(tailLength)

        // Snap cuts inside words to nearby whitespace without dropping long spans.
        let boundarySearchLength = 80
        if head.last?.isWhitespace == false, !transcript[head.endIndex].isWhitespace,
           let boundary = head.dropFirst().suffix(boundarySearchLength).lastIndex(where: \.isWhitespace) {
            head = head[..<boundary]
        }
        if tail.first?.isWhitespace == false, !transcript[transcript.index(before: tail.startIndex)].isWhitespace,
           let boundary = tail.dropLast().prefix(boundarySearchLength).firstIndex(where: \.isWhitespace) {
            tail = tail[tail.index(after: boundary)...]
        }
        return String(head) + separator + String(tail)
    }

    public static func listInstalledModels(endpoint: URL = defaultEndpoint,
                                           transport: any HTTPTransport = LoopbackHTTPTransport()) async throws -> [String] {
        let endpoint = try LoopbackEndpointValidator.validated(endpoint)
        let openAI = endpoint.path.lowercased().contains("/v1/")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: true) else {
            throw LLMError.insecureEndpoint
        }
        components.path = openAI ? "/v1/models" : "/api/tags"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw LLMError.insecureEndpoint }
        var request = URLRequest(url: try LoopbackEndpointValidator.validated(url))
        request.httpMethod = "GET"
        let (data, response) = try await transport.send(request, uploadingFile: nil)
        guard (200..<300).contains(response.statusCode) else { throw LLMError.httpStatus(response.statusCode) }

        let decoder = JSONDecoder()
        let ids = if openAI {
            try decoder.decode(OpenAIModelsResponse.self, from: data).data.map(\.id)
        } else {
            try decoder.decode(OllamaModelsResponse.self, from: data).models.map(\.name)
        }
        return Set(ids).sorted()
    }

    private func complete(_ prompt: String, privacyMode: Bool = false) async throws -> String {
        try Task.checkCancellation()
        let endpoint = try LoopbackEndpointValidator.validated(endpoint)
        let model = self.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw LLMError.emptyResponse }

        let path = endpoint.path.lowercased()
        let generate = path.hasSuffix("/api/generate")
        let ollama = generate || path.hasSuffix("/api/chat")
        if privacyMode || localWeights != nil {
            let name = model.lowercased()
            guard !name.hasSuffix(":cloud"), !name.hasSuffix("-cloud") else {
                throw LocalLoopbackLLMError.remoteModelBlocked
            }
            if privacyMode {
                try await LocalWeightsCheck.probe(endpoint: endpoint, model: model, ollama: ollama, transport: transport)
            } else if let localWeights {
                try await localWeights.verify(endpoint: endpoint, model: model, ollama: ollama, transport: transport)
            }
            try Task.checkCancellation()
        }
        var body = ChatRequest(model: model, messages: generate ? nil : [ChatMessage(role: .user, content: prompt)],
                               prompt: generate ? prompt : nil)
        if ollama {
            body.stream = false
            body.think = false
            body.keepAlive = keepAlive
            body.options = ChatRequest.Options(
                temperature: temperature,
                numCtx: Self.recommendedContextLength(forPrompt: prompt, maxContext: maxContext)
            )
        } else {
            body.temperature = temperature
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        request.httpBody = try encoder.encode(body)
        try Task.checkCancellation()
        var (data, response) = try await transport.send(request, uploadingFile: nil)
        if ollama, response.statusCode == 400, String(decoding: data, as: UTF8.self).lowercased().contains("think") {
            try Task.checkCancellation()
            body.think = nil
            request.httpBody = try encoder.encode(body)
            (data, response) = try await transport.send(request, uploadingFile: nil)
        }
        guard (200..<300).contains(response.statusCode) else { throw LLMError.httpStatus(response.statusCode) }

        let decoder = JSONDecoder()
        let content = if generate {
            try decoder.decode(OllamaGenerateResponse.self, from: data).response
        } else if ollama {
            try decoder.decode(OllamaChatResponse.self, from: data).message?.content
        } else {
            try decoder.decode(OpenAIChatResponse.self, from: data).choices.first?.message.content
        }
        guard let text = content?
            .replacingOccurrences(of: "(?is)<think>.*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { throw LLMError.emptyResponse }
        return text
    }

    private struct ChatRequest: Encodable {
        struct Options: Encodable {
            let temperature: Double
            let numCtx: Int

            enum CodingKeys: String, CodingKey {
                case temperature
                case numCtx = "num_ctx"
            }
        }
        let model: String
        let messages: [ChatMessage]?
        let prompt: String?
        var temperature: Double?
        var stream: Bool?
        var think: Bool?
        var keepAlive: String?
        var options: Options?

        enum CodingKeys: String, CodingKey {
            case model, messages, prompt, temperature, stream, think, options
            case keepAlive = "keep_alive"
        }
    }

    private struct ResponseMessage: Decodable { let content: String? }

    private struct OllamaChatResponse: Decodable { let message: ResponseMessage? }

    private struct OllamaGenerateResponse: Decodable { let response: String? }

    private struct OpenAIChatResponse: Decodable {
        struct Choice: Decodable { let message: ResponseMessage }
        let choices: [Choice]
    }

    private struct OllamaModelsResponse: Decodable {
        struct Model: Decodable { let name: String }
        let models: [Model]
    }

    private struct OpenAIModelsResponse: Decodable {
        struct Model: Decodable { let id: String }
        let data: [Model]
    }

    // Each provider has one immutable origin and model.
    private actor LocalWeightsCheck {
        private var check: Task<Void, any Error>?

        func verify(endpoint: URL, model: String, ollama: Bool, transport: any HTTPTransport) async throws {
            if let check { return try await check.value }
            let task = Task { try await Self.probe(endpoint: endpoint, model: model, ollama: ollama, transport: transport) }
            check = task
            do {
                try await task.value
            } catch {
                if error as? LocalLoopbackLLMError != .remoteModelBlocked { check = nil }
                throw error
            }
        }

        static func probe(endpoint: URL, model: String, ollama: Bool,
                          transport: any HTTPTransport) async throws {
            guard var origin = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
                throw LLMError.insecureEndpoint
            }
            origin.query = nil
            origin.fragment = nil
            origin.path = "/api/show"
            guard let showURL = origin.url else { throw LLMError.insecureEndpoint }
            var show = URLRequest(url: showURL, timeoutInterval: 5)
            show.httpMethod = "POST"
            show.setValue("application/json", forHTTPHeaderField: "Content-Type")
            show.httpBody = try JSONEncoder().encode(["name": model])
            try Task.checkCancellation()
            let (showData, showResponse) = try await transport.send(show, uploadingFile: nil)
            let showFound = (200..<300).contains(showResponse.statusCode)
            if showFound {
                guard let metadata = try JSONSerialization.jsonObject(with: showData) as? [String: Any] else {
                    throw LocalLoopbackLLMError.localWeightsUnverified
                }
                if hasRemoteFields(metadata) { throw LocalLoopbackLLMError.remoteModelBlocked }
            } else if showResponse.statusCode != 404 {
                throw LocalLoopbackLLMError.localWeightsUnverified
            }

            origin.path = "/api/tags"
            guard let tagsURL = origin.url else { throw LLMError.insecureEndpoint }
            try Task.checkCancellation()
            let (tagsData, tagsResponse) = try await transport.send(URLRequest(url: tagsURL, timeoutInterval: 5),
                                                                  uploadingFile: nil)
            if tagsResponse.statusCode == 404 {
                guard showFound || !ollama else { throw LocalLoopbackLLMError.localWeightsUnverified }
                return
            }
            guard (200..<300).contains(tagsResponse.statusCode),
                  let metadata = try JSONSerialization.jsonObject(with: tagsData) as? [String: Any],
                  let models = metadata["models"] as? [[String: Any]] else {
                throw LocalLoopbackLLMError.localWeightsUnverified
            }
            let name = canonicalModelName(model)
            if models.contains(where: { entry in
                ["name", "model"].contains { key in
                    (entry[key] as? String).map(canonicalModelName) == name
                } && hasRemoteFields(entry)
            }) {
                throw LocalLoopbackLLMError.remoteModelBlocked
            }
            guard showFound else { throw LocalLoopbackLLMError.localWeightsUnverified }
        }

        private static func canonicalModelName(_ name: String) -> String {
            let parts = name.lowercased().split(separator: "/")
            let model = String(parts.last ?? "")
            let tagless = model.hasSuffix(":latest") ? String(model.dropLast(":latest".count)) : model
            let namespace = parts.dropLast().last ?? "library"
            let registry = parts.count > 2 ? parts[parts.count - 3] : "registry.ollama.ai"
            return "\(registry)/\(namespace)/\(tagless)"
        }

        private static func hasRemoteFields(_ value: Any) -> Bool {
            if let fields = value as? [String: Any] {
                for key in ["remote_host", "remote_model"] {
                    if let field = fields[key] as? String, !field.isEmpty { return true }
                }
                return fields.values.contains(where: hasRemoteFields)
            }
            if let members = value as? [Any] { return members.contains(where: hasRemoteFields) }
            return false
        }
    }
}
