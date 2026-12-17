import ListenCore
import Testing

struct AudioClipRangeTests {
    @Test
    func clampsEndpointsToAudioDuration() throws {
        let clip = try AudioClipRange(startSec: -5, endSec: 20, totalDurationSec: 12)
        #expect(clip.startSec == 0)
        #expect(clip.endSec == 12)
        #expect(clip.durationSec == 12)
        #expect(clip.embeddingEndSec == 12)
        let equivalent = try AudioClipRange(startSec: 0, endSec: 12, totalDurationSec: 12)
        #expect(clip == equivalent)
    }

    @Test
    func requiresTwoSecondsAfterClamping() throws {
        let clip = try AudioClipRange(startSec: 4, endSec: 7, totalDurationSec: 6)
        #expect(clip.durationSec == VoiceprintStore.minSpeechDuration)
        #expect(throws: VoiceprintStoreError.insufficientSpeech) {
            try AudioClipRange(startSec: 0, endSec: 1.99, totalDurationSec: 8)
        }
        #expect(throws: VoiceprintStoreError.insufficientSpeech) {
            try AudioClipRange(startSec: 5, endSec: 10, totalDurationSec: 6)
        }
    }

    @Test
    func capsEmbeddingAtThirtySecondsFromClipStart() throws {
        let clip = try AudioClipRange(startSec: 41.5, endSec: 100, totalDurationSec: 90)
        #expect(clip.durationSec == 48.5)
        #expect(clip.embeddingEndSec == 71.5)
        let frames = try #require(clip.embeddingFrames(sampleRate: 48_000))
        #expect(frames.offset == 1_992_000)
        #expect(frames.count == 1_440_000)
    }

    @Test
    func rejectsInvalidRanges() {
        let cases: [(Double, Double, Double)] = [
            (.nan, 8, 10), (1, .nan, 10), (-.infinity, 8, 10), (1, .infinity, 10),
            (1, 8, .nan), (1, 8, .infinity), (7, 1, 10), (3, 3, 10),
            (11, 15, 10), (-5, -1, 10), (0, 8, 0), (0, 8, -1),
        ]
        for (start, end, total) in cases {
            #expect(throws: VoiceprintStoreError.insufficientSpeech) {
                try AudioClipRange(startSec: start, endSec: end, totalDurationSec: total)
            }
        }
    }

    @Test
    func mapsFractionalTimeBoundariesToSourceFrames() throws {
        let clip = try AudioClipRange(startSec: 0.125, endSec: 2.375, totalDurationSec: 3)
        let frames = try #require(clip.embeddingFrames(sampleRate: 44_100))
        #expect(frames.offset == 5_512)
        #expect(frames.count == 99_225)
    }

    @Test
    func keepsFrameDerivedTimestampsAtTheOriginalFrame() throws {
        let rate = 48_000.0
        let clip = try AudioClipRange(startSec: 27 / rate, endSec: 123_456 / rate, totalDurationSec: 3)
        let frames = try #require(clip.embeddingFrames(sampleRate: rate))
        #expect(frames.offset == 27)
        #expect(frames.count == 123_429)
    }

    @Test(arguments: [Double(0), -1, .nan, .infinity, .greatestFiniteMagnitude])
    func rejectsInvalidOrUnrepresentableSampleRates(rate: Double) throws {
        let clip = try AudioClipRange(startSec: 1, endSec: 4, totalDurationSec: 6)
        #expect(clip.embeddingFrames(sampleRate: rate) == nil)
    }
}
