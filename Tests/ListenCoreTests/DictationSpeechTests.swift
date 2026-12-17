import Synchronization
import Testing
@testable import ListenCore

struct DictationSpeechTests {
    @Test(arguments: SpeechEngine.allCases, [false, true])
    func resolvesPrivateDictationToCachedParakeet(engine: SpeechEngine, privateSession: Bool) {
        for privacyMode in [false, true] {
            let route = DictationSpeechRoute(engine: engine, privateSession: privateSession, privacyMode: privacyMode)
            if privateSession || privacyMode {
                #expect(route == .parakeet(cachedModelsOnly: true))
            } else if engine == .parakeet {
                #expect(route == .parakeet(cachedModelsOnly: false))
            } else {
                #expect(route == .assemblyAI)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func privacyCancelsTheDownloadAndLoadsFromCache() async throws {
        let events = AsyncStream<Bool>.makeStream()
        defer { events.continuation.finish() }
        let cache = DictationParakeetCache { cachedModelsOnly in
            if cachedModelsOnly { return "cached" }
            events.continuation.yield(true)
            do {
                try await Task.sleep(for: .seconds(30))
                return "downloaded"
            } catch {
                events.continuation.yield(false)
                throw error
            }
        }

        cache.warm(cachedModelsOnly: false)
        var download = events.stream.makeAsyncIterator()
        #expect(await download.next() == true)
        cache.requireCachedModels()
        #expect(try await cache.provider(cachedModelsOnly: true) == "cached")
        #expect(await download.next() == false)
        #expect(try await cache.provider(cachedModelsOnly: false) == "cached")
    }

    @Test
    @MainActor
    func failedWarmCanRetryAndReadyProviderWorksInPrivacyMode() async throws {
        struct Unavailable: Error {}
        let modes = Mutex<[Bool]>([])
        let cache = DictationParakeetCache { cachedModelsOnly in
            let count = modes.withLock { modes in
                modes.append(cachedModelsOnly)
                return modes.count
            }
            if count == 1 { throw Unavailable() }
            return count
        }

        cache.warm(cachedModelsOnly: false)
        do {
            _ = try await cache.provider(cachedModelsOnly: false)
            Issue.record("Expected the first model load to fail")
        } catch {
            #expect(error is Unavailable)
        }

        #expect(try await cache.provider(cachedModelsOnly: false) == 2)
        cache.requireCachedModels()
        #expect(try await cache.provider(cachedModelsOnly: true) == 2)
        #expect(modes.withLock { $0 } == [false, false])
    }
}
