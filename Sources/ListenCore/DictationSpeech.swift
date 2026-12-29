public enum SpeechEngine: String, CaseIterable, Identifiable, Sendable {
    case assemblyAI = "AssemblyAI"
    case parakeet = "Parakeet Ultra"

    public static let defaultEngine: SpeechEngine = .parakeet

    public var id: Self { self }
    public var displayName: String { self == .parakeet ? "Parakeet Ultra (On-Device)" : rawValue }

    public static func resolve(from rawValue: String?) -> SpeechEngine {
        rawValue.flatMap(SpeechEngine.init(rawValue:)) ?? defaultEngine
    }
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
    private let idleEvictionDelay: Duration?
    private var evictionTask: Task<Void, Never>?
    private var evictionGeneration: UInt64 = 0
    private var pinCount = 0

    public init(idleEvictionDelay: Duration? = .seconds(300),
                load: @escaping @Sendable (Bool) async throws -> Provider) {
        self.idleEvictionDelay = idleEvictionDelay
        self.load = load
    }

    deinit {
        evictionTask?.cancel()
    }

    public func pin() {
        pinCount += 1
        evictionGeneration &+= 1
        evictionTask?.cancel()
        evictionTask = nil
    }

    public func unpin() {
        pinCount = max(0, pinCount - 1)
        scheduleIdleEvictionIfReady()
    }

    public func requireCachedModels() {
        guard case .loading(false, let task) = state else { return }
        task.cancel()
        state = nil
    }

    public func warm(cachedModelsOnly: Bool) {
        evictionGeneration &+= 1
        evictionTask?.cancel()
        evictionTask = nil
        if cachedModelsOnly { requireCachedModels() }
        guard state == nil else {
            scheduleIdleEvictionIfReady()
            return
        }
        let task = Task { [weak self, load] in
            do {
                try Task.checkCancellation()
                let provider = try await load(cachedModelsOnly)
                try Task.checkCancellation()
                self?.state = .ready(provider)
                self?.scheduleIdleEvictionIfReady()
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
        case .ready(let provider):
            scheduleIdleEvictionIfReady()
            return provider
        case .loading(_, let task):
            return try await task.value
        case nil:
            throw CancellationError()
        }
    }

    private func scheduleIdleEvictionIfReady() {
        evictionGeneration &+= 1
        let generation = evictionGeneration
        evictionTask?.cancel()
        evictionTask = nil
        guard pinCount == 0, let delay = idleEvictionDelay, case .ready = state else { return }
        let tolerance: Duration = delay >= .seconds(30) ? .seconds(15) : .milliseconds(10)
        evictionTask = Task { [weak self] in
            do { try await Task.sleep(for: delay, tolerance: tolerance) } catch { return }
            guard !Task.isCancelled, let self,
                  self.evictionGeneration == generation,
                  self.pinCount == 0, case .ready = self.state else { return }
            self.state = nil
            self.evictionTask = nil
        }
    }
}
