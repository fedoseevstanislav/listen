public enum SpeechEngine: String, CaseIterable, Identifiable, Sendable {
    case assemblyAI = "AssemblyAI"
    case parakeet = "Parakeet Ultra"

    public var id: Self { self }
    public var displayName: String { self == .parakeet ? "Parakeet Ultra (On-Device)" : rawValue }
}

public enum DictationSpeechRoute: Equatable, Sendable {
    case assemblyAI
    case parakeet(cachedModelsOnly: Bool)

    public init(engine: SpeechEngine, privateSession: Bool, privacyMode: Bool) {
        let requiresCachedModels = privateSession || privacyMode
        self = requiresCachedModels || engine == .parakeet
            ? .parakeet(cachedModelsOnly: requiresCachedModels) : .assemblyAI
    }
}

@MainActor
public final class DictationParakeetCache<Provider: Sendable> {
    private enum State {
        case loading(cachedModelsOnly: Bool, task: Task<Provider, any Error>)
        case ready(Provider)
    }

    private var state: State?
    private let load: @Sendable (Bool) async throws -> Provider

    public init(load: @escaping @Sendable (Bool) async throws -> Provider) {
        self.load = load
    }

    public func requireCachedModels() {
        guard case .loading(false, let task) = state else { return }
        task.cancel()
        state = nil
    }

    public func warm(cachedModelsOnly: Bool) {
        if cachedModelsOnly { requireCachedModels() }
        guard state == nil else { return }
        let task = Task { [weak self, load] in
            do {
                try Task.checkCancellation()
                let provider = try await load(cachedModelsOnly)
                try Task.checkCancellation()
                self?.state = .ready(provider)
                return provider
            } catch {
                if !Task.isCancelled { self?.state = nil }
                throw error
            }
        }
        state = .loading(cachedModelsOnly: cachedModelsOnly, task: task)
    }

    public func provider(cachedModelsOnly: Bool) async throws -> Provider {
        warm(cachedModelsOnly: cachedModelsOnly)
        switch state {
        case .ready(let provider): return provider
        case .loading(_, let task): return try await task.value
        case nil: throw CancellationError()
        }
    }
}
