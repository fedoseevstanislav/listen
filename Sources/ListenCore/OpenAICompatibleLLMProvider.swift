import Foundation

public struct OpenAICompatibleLLMProvider: LLMProvider {
    public let id = "openai-compatible"
    public let isCloud = true
    private let endpoint: URL
    private let apiKey: String
    private let model: String
    private let transport: any HTTPTransport

    private let enhanceTemplate: EnhanceTemplate
    private let vocabularyTerms: [String]

    public init(apiKey: String, model: String,
                endpoint: URL = URL(string: "https://api.openai.com/v1/chat/completions")!,
                transport: any HTTPTransport = URLSessionHTTPTransport(),
                enhanceTemplate: EnhanceTemplate = .auto, vocabularyTerms: [String] = []) {
        self.enhanceTemplate = enhanceTemplate
        self.vocabularyTerms = vocabularyTerms
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.model = model
        self.transport = transport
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
        guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil else { throw LLMError.insecureEndpoint }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            ChatRequest(model: model, messages: [ChatMessage(role: .user, content: prompt)])
        )
        try Task.checkCancellation()
        let (data, response) = try await transport.send(request, uploadingFile: nil)
        guard (200..<300).contains(response.statusCode) else { throw LLMError.httpStatus(response.statusCode) }
        let result = try JSONDecoder().decode(ChatResponse.self, from: data)
        guard let text = result.choices.first?.message.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { throw LLMError.emptyResponse }
        return text
    }

    private struct ChatRequest: Encodable {
        let model: String
        let messages: [ChatMessage]
    }
    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
        }
        let choices: [Choice]
    }
}
