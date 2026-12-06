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

    public init(model: String = defaultModel, endpoint: URL = defaultEndpoint, temperature: Double = 0.1,
                keepAlive: String = "2m", maxContext: Int = 65_536,
                transport: any HTTPTransport = LoopbackHTTPTransport()) {
        self.model = model
        self.endpoint = endpoint
        self.temperature = temperature
        self.keepAlive = keepAlive
        self.maxContext = maxContext
        self.transport = transport
    }

    public func enhanceNotes(rawNotes: String, transcript: String, title: String,
                             privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.enhance(notes: rawNotes, transcript: transcript, title: title))
    }

    public func chat(question: String, history: [ChatMessage], transcript: String, notes: String,
                     privacyMode: Bool) async throws -> String {
        try await complete(MeetingPromptText.chat(question: question, history: history, transcript: transcript,
                                                  notes: notes))
    }

    public func suggestTitle(transcript: String, notes: String, privacyMode: Bool) async throws -> String {
        let excerpt = Self.titleTranscriptExcerpt(transcript)
        let response = try await complete(MeetingPromptText.suggestTitle(transcript: excerpt, notes: notes))
        return try MeetingTitleGenerator.cleanCloudTitle(response)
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

    private func complete(_ prompt: String) async throws -> String {
        try Task.checkCancellation()
        let endpoint = try LoopbackEndpointValidator.validated(endpoint)
        let model = self.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw LLMError.emptyResponse }

        let ollama = endpoint.path.lowercased().hasSuffix("/api/chat")
        var body = ChatRequest(model: model, messages: [ChatMessage(role: .user, content: prompt)])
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
        var (data, response) = try await transport.send(request, uploadingFile: nil)
        if ollama, response.statusCode == 400, String(decoding: data, as: UTF8.self).lowercased().contains("think") {
            try Task.checkCancellation()
            body.think = nil
            request.httpBody = try encoder.encode(body)
            (data, response) = try await transport.send(request, uploadingFile: nil)
        }
        guard (200..<300).contains(response.statusCode) else { throw LLMError.httpStatus(response.statusCode) }

        let decoder = JSONDecoder()
        let content = if ollama {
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
        let messages: [ChatMessage]
        var temperature: Double?
        var stream: Bool?
        var think: Bool?
        var keepAlive: String?
        var options: Options?

        enum CodingKeys: String, CodingKey {
            case model, messages, temperature, stream, think, options
            case keepAlive = "keep_alive"
        }
    }

    private struct ResponseMessage: Decodable { let content: String? }

    private struct OllamaChatResponse: Decodable { let message: ResponseMessage? }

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
}
