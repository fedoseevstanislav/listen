import AppKit
import Carbon.HIToolbox
import Foundation
import Synchronization
import Testing
@testable import ListenCore

@Suite
struct DictationControllerTests {
    private enum FixtureError: Error { case transcription }

    private final class EmptyPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                        provideDataForType type: NSPasteboard.PasteboardType) {}
    }

    private actor Audio: DictationAudioCapturer {
        let url: URL
        let speech: Bool
        private(set) var stops = 0

        init(paths: StoragePaths, speech: Bool = true) {
            self.speech = speech
            url = paths.privateRoot.appendingPathComponent("dictation-tmp/fixture.wav")
        }

        func start() throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let writer = try WavChunkWriter(url: url)
            if speech {
                try Array(repeating: Int16(1_024), count: 320).withUnsafeBufferPointer { try writer.append($0) }
            }
            try writer.close()
        }

        func stop() -> DictationRecording {
            stops += 1
            #expect(FileManager.default.fileExists(atPath: url.path))
            return DictationRecording(wavURL: url, hasSpeech: speech)
        }
    }

    @Test(arguments: [0.349, 0.350, 0.400])
    func smartDictationUsesTapToLatchAndHoldToTranscribe(duration: TimeInterval) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let provider = Provider(text: "Ask Acme Labs.")
        let inserter = Inserter(wavURL: audio.url)
        let clock = Mutex<TimeInterval>(10)
        let dictionary = PersonalDictionary(replacements: [
            ReplacementRule(spoken: "Acme Labs", written: "AcmeLabs"),
        ])
        let controller = DictationController(audio: audio, textInserter: inserter,
            monotonicClock: { clock.withLock { $0 } }, dictionary: { dictionary }) { _ in
            STTDispatcher(provider: provider)
        }
        #expect(DictationMode(rawValue: "Hold to Dictate") == .pushToTalk)
        #expect(DictationMode(rawValue: "Press to Toggle") == .toggle)
        #expect(DictationMode.smart.rawValue == "smart")

        await controller.handle(.hotkeyPressed, mode: .smart, privacyMode: false)
        #expect(await controller.state == .listening)
        clock.withLock { $0 += duration }
        await controller.handle(.hotkeyReleased, mode: .smart, privacyMode: false)
        if duration < 0.35 {
            #expect(await controller.state == .listening)
            #expect(await audio.stops == 0)
            await controller.handle(.hotkeyPressed, mode: .smart, privacyMode: false)
        }
        await controller.waitForCompletion()
        await controller.handle(.hotkeyReleased, mode: .smart, privacyMode: false)
        #expect(await controller.state == .idle)
        #expect(await audio.stops == 1)
        #expect(await inserter.texts == ["Ask AcmeLabs."])
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))
    }

    @Test(arguments: [true, false])
    func escapeCancelsHotkeyAndMenuRecording(fromHotkey: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let provider = Provider()
        let inserter = Inserter(wavURL: audio.url)
        let controller = DictationController(audio: audio, textInserter: inserter) { _ in
            STTDispatcher(provider: provider)
        }
        await controller.handle(.escapeCancel, privacyMode: false)
        #expect(await audio.stops == 0)
        await controller.handle(fromHotkey ? .hotkeyPressed : .menuToggle, mode: .smart, privacyMode: false)
        await controller.handle(.escapeCancel, privacyMode: false)
        await controller.handle(.hotkeyReleased, mode: .smart, privacyMode: false)
        #expect(await controller.state == .idle)
        #expect(await audio.stops == 1)
        #expect(await provider.reads == 0)
        #expect(await inserter.texts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))
    }

    @Test(arguments: DictationMode.allCases)
    func modifierChordCancelsTheRecordingBeforeRelease(mode: DictationMode) async throws {
        #expect(GlobalHotkeyManager.isChordKey(UInt16(kVK_ANSI_C)))
        #expect(!GlobalHotkeyManager.isChordKey(UInt16(kVK_RightOption)))
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let provider = Provider()
        let inserter = Inserter(wavURL: audio.url)
        let controller = DictationController(audio: audio, textInserter: inserter) { _ in
            STTDispatcher(provider: provider)
        }
        await controller.handle(.hotkeyPressed, mode: mode, privacyMode: false)
        await controller.handle(.chordCancel, mode: mode, privacyMode: false)
        await controller.handle(.hotkeyReleased, mode: mode, privacyMode: false)
        #expect(await controller.state == .idle)
        #expect(await audio.stops == 1)
        #expect(await provider.reads == 0)
        #expect(await inserter.texts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))
    }

    private actor Provider: STTProvider {
        nonisolated let id: String
        nonisolated let isCloud: Bool
        private let text: String
        private let fails: Bool
        private(set) var reads = 0
        private(set) var privacyModes: [Bool] = []

        init(cloud: Bool = false, text: String = "Recorded decision.", fails: Bool = false) {
            id = cloud ? "cloud-fixture" : "fluidaudio-parakeet-ultra"
            isCloud = cloud
            self.text = text
            self.fails = fails
        }

        func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                        privacyMode: Bool) throws -> [TranscriptTurn] {
            privacyModes.append(privacyMode)
            reads += 1
            let wav = try Data(contentsOf: wavURL)
            #expect(wav.starts(with: Data("RIFF".utf8)))
            if fails { throw FixtureError.transcription }
            return [TranscriptTurn(startSec: 0, endSec: 0.02, track: track, speaker: "Me",
                                   speakerSource: .trackDefault, text: text)]
        }
    }

    private actor WaitingCloud: STTProvider {
        nonisolated let id = "waiting-cloud-fixture"
        nonisolated let isCloud = true
        nonisolated let started: AsyncStream<Void>
        private let signal: AsyncStream<Void>.Continuation

        init() {
            let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            started = stream.stream
            signal = stream.continuation
        }

        func transcribe(wavURL: URL, track: AudioTrack, captureMode: CaptureMode,
                        privacyMode: Bool) async throws -> [TranscriptTurn] {
            signal.yield(())
            try await Task.sleep(for: .seconds(2))
            return []
        }
    }

    private actor Transport: HTTPTransport {
        private(set) var requests = 0

        func send(_ request: URLRequest, uploadingFile file: URL?) throws -> (Data, HTTPURLResponse) {
            requests += 1
            if let file { _ = try Data(contentsOf: file) }
            throw FixtureError.transcription
        }
    }

    private actor Inserter: TextInserting {
        private(set) var texts: [String] = []
        private(set) var learningPermissions: [Bool] = []
        private(set) var recordingPresentDuringPaste = false
        let wavURL: URL

        init(wavURL: URL) { self.wavURL = wavURL }

        func insert(_ text: String) {
            texts.append(text)
            recordingPresentDuringPaste = FileManager.default.fileExists(atPath: wavURL.path)
        }

        func insert(_ text: String, allowsLearning: Bool) async {
            learningPermissions.append(allowsLearning)
            insert(text)
        }
    }

    private actor PolishProvider: LLMProvider {
        nonisolated let id = "polish-fixture"
        nonisolated let isCloud = true
        let outcome: String
        private(set) var inputs: [String] = []
        private(set) var vocabularies: [[String]] = []

        init(outcome: String) { self.outcome = outcome }

        func polishDictation(text: String, vocabulary: [String], privacyMode: Bool) async throws -> String {
            inputs.append(text)
            vocabularies.append(vocabulary)
            if outcome == "error" { throw FixtureError.transcription }
            if outcome == "timeout" { try await Task.sleep(for: .seconds(30)) }
            return "\"Use tokens in the reply.\""
        }

        func enhanceNotes(rawNotes: String, transcript: String, title: String, privacyMode: Bool) async throws -> String {
            throw FixtureError.transcription
        }

        func chat(question: String, history: [ChatMessage], transcript: String, notes: String,
                  privacyMode: Bool) async throws -> String {
            throw FixtureError.transcription
        }
    }

    @Test(arguments: ["success", "error", "timeout", "private"])
    func cleansBeforePolishingAndFallsBackWhenPolishCannotRun(outcome: String) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let speech = Provider(text: "Uh, use use topics in the response")
        let inserter = Inserter(wavURL: audio.url)
        let llm = PolishProvider(outcome: outcome)
        let dispatcher = LLMDispatcher(provider: llm)
        let dictionary = PersonalDictionary(terms: ["tokens"], replacements: [
            ReplacementRule(spoken: "response", written: "reply"),
        ])
        let isPrivate = outcome == "private"
        let controller = DictationController(
            audio: audio, textInserter: inserter, dictionary: { dictionary }, cleanFillers: { true },
            polishText: { text, vocabulary, privacy in
                #expect(privacy == isPrivate)
                let timeout: Duration = outcome == "timeout" ? .milliseconds(100) : .seconds(5)
                return await DictationCleanup.polish(text, timeout: timeout) {
                    try await dispatcher.polishDictation(text: text, vocabulary: vocabulary, privacyMode: privacy)
                }
            }
        ) { _ in STTDispatcher(provider: speech) }

        await controller.handle(.menuToggle, privacyMode: isPrivate)
        await controller.handle(.menuToggle, privacyMode: false)
        await controller.waitForCompletion()

        let layerOne = "Use topics in the reply"
        let expectedText = outcome == "success" ? "Use tokens in the reply." : layerOne
        #expect(await controller.state == .idle)
        #expect(await inserter.texts == [expectedText])
        #expect(await inserter.learningPermissions == [!isPrivate])
        if isPrivate {
            #expect(await llm.inputs.isEmpty)
        } else if outcome != "timeout" {
            #expect(await llm.inputs == [layerOne])
            #expect(await llm.vocabularies == [dictionary.terms])
        }
    }

    @Test
    func fillerOnlyDictationSkipsPolishAndPaste() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let provider = Provider(text: "Um, hmm…")
        let inserter = Inserter(wavURL: audio.url)
        let controller = DictationController(audio: audio, textInserter: inserter, cleanFillers: { true },
                                             polishText: { text, _, _ in
            Issue.record("Polish was invoked for empty dictation")
            return text
        }) { _ in STTDispatcher(provider: provider) }

        await controller.handle(.menuToggle, privacyMode: false)
        await controller.handle(.menuToggle, privacyMode: false)
        await controller.waitForCompletion()

        #expect(await controller.state == .idle)
        #expect(await inserter.texts.isEmpty)
    }

    @Test
    func orphanSweepRemovesOnlyRegularWAVsInDictationDirectory() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        try AudioArchiveSweeper.sweepOrphanedTempAudio(in: paths)

        let directory = paths.privateRoot.appendingPathComponent("dictation-tmp", isDirectory: true)
        let nested = directory.appendingPathComponent("nested.wav", isDirectory: true)
        let archive = paths.privateRoot.appendingPathComponent("audio", isDirectory: true)
        let files = FileManager.default
        for folder in [nested, archive, paths.exportRoot] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let orphans = ["first.wav", "second.wav"].map { directory.appendingPathComponent($0) }
        let archived = archive.appendingPathComponent("archived.wav")
        let untouched = [archived, nested.appendingPathComponent("nested.wav"),
                         directory.appendingPathComponent("fixture.txt"),
                         paths.exportRoot.appendingPathComponent("exported.wav")]
        let payload = Data("RIFF".utf8)
        for url in orphans + untouched { try payload.write(to: url) }
        let symlink = directory.appendingPathComponent("linked.wav")
        try files.createSymbolicLink(at: symlink, withDestinationURL: archived)

        try AudioArchiveSweeper.sweepOrphanedTempAudio(in: paths)

        for url in orphans { #expect(!files.fileExists(atPath: url.path)) }
        for url in untouched {
            let bytes = try Data(contentsOf: url)
            #expect(bytes == payload)
        }
        let destination = try files.destinationOfSymbolicLink(atPath: symlink.path)
        #expect(destination == archived.path)
    }

    @Test
    func orphanSweepRefusesRedirectedDictationDirectory() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let files = FileManager.default
        for folder in [paths.privateRoot, paths.exportRoot] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let outside = paths.exportRoot.appendingPathComponent("outside.wav")
        let payload = Data("RIFF".utf8)
        try payload.write(to: outside)
        let symlink = paths.privateRoot.appendingPathComponent("dictation-tmp")
        try files.createSymbolicLink(at: symlink, withDestinationURL: paths.exportRoot)

        do {
            try AudioArchiveSweeper.sweepOrphanedTempAudio(in: paths)
            Issue.record("Expected the sweep to reject a redirected directory")
        } catch {
            #expect(error as? StoragePathError == .redirectedDirectory)
        }
        let bytes = try Data(contentsOf: outside)
        #expect(bytes == payload)
    }

    @Test
    func privateDictationBlocksCloudBeforeProviderReadOrTransportAndDeletesAudio() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let cloud = Provider(cloud: true)
        let transport = Transport()
        let providers: [any STTProvider] = [cloud, AssemblyAIProvider(apiKey: "", transport: transport)]

        for provider in providers {
            let audio = Audio(paths: paths)
            let inserter = Inserter(wavURL: audio.url)
            let controller = DictationController(audio: audio, textInserter: inserter) { _ in
                STTDispatcher(provider: provider)
            }
            await controller.handle(.hotkeyPressed, privacyMode: true)
            await controller.handle(.hotkeyPressed, privacyMode: false)
            await controller.waitForCompletion()

            #expect(await controller.state == .error("Privacy Mode requires Parakeet Ultra for dictation."))
            #expect(await inserter.texts.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: audio.url.path))
        }
        #expect(await cloud.reads == 0)
        #expect(await transport.requests == 0)
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    @Test
    func disablingShortcutCancelsToggleDictationAndLeavesMenuDictationAlone() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let provider = Provider()
        let inserter = Inserter(wavURL: audio.url)
        let controller = DictationController(audio: audio, textInserter: inserter) { _ in
            STTDispatcher(provider: provider)
        }

        await controller.handle(.hotkeyPressed, mode: .toggle, privacyMode: false)
        #expect(await controller.state == .listening)
        await controller.cancelHotkeySession()
        #expect(await controller.state == .idle)
        #expect(await audio.stops == 1)
        #expect(await provider.reads == 0)
        #expect(await inserter.texts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))

        await controller.handle(.menuToggle, privacyMode: false)
        await controller.cancelHotkeySession()
        #expect(await controller.state == .listening)
        await controller.handle(.menuToggle, privacyMode: false)
        await controller.waitForCompletion()
        #expect(await inserter.texts == ["Recorded decision."])
    }

    @Test
    func pushToTalkUsesLocalANEWhenPrivacyTurnsOnAndUnlinksBeforeInserting() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let audio = Audio(paths: paths)
        let local = Provider()
        let cloud = Provider(cloud: true)
        let inserter = Inserter(wavURL: audio.url)
        let controller = DictationController(audio: audio, textInserter: inserter) { privacy in
            if privacy { return STTDispatcher(provider: local) }
            return STTDispatcher(provider: cloud)
        }
        await controller.handle(.hotkeyPressed, mode: .pushToTalk, privacyMode: false)
        await controller.handle(.hotkeyPressed, mode: .pushToTalk, privacyMode: false)
        #expect(await controller.state == .listening)
        await controller.handle(.hotkeyReleased, mode: .pushToTalk, privacyMode: true)
        await controller.waitForCompletion()

        #expect(await controller.state == .idle)
        #expect(await local.privacyModes == [true])
        #expect(await cloud.reads == 0)
        #expect(await inserter.texts == ["Recorded decision."])
        #expect(await inserter.recordingPresentDuringPaste == false)
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func privacyStaysLatchedUntilDictationEnds(whileSelectingProvider: Bool) async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let local = Provider()
        let cloud = Provider(cloud: true)
        let inserter = Inserter(wavURL: audio.url)
        let startedSelecting = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let resumeSelection = AsyncStream<Void>.makeStream()
        let controller = DictationController(audio: audio, textInserter: inserter, isPrivacyEnabled: { false }) { privacy in
            if privacy { return STTDispatcher(provider: local) }
            startedSelecting.continuation.yield(())
            var resume = resumeSelection.stream.makeAsyncIterator()
            _ = await resume.next()
            return STTDispatcher(provider: cloud)
        }

        await controller.handle(.menuToggle, privacyMode: false)
        if !whileSelectingProvider { await controller.privacyModeEnabled() }
        await controller.handle(.menuToggle, privacyMode: false)
        if whileSelectingProvider {
            var selecting = startedSelecting.stream.makeAsyncIterator()
            _ = await selecting.next()
            await controller.privacyModeEnabled()
        }
        resumeSelection.continuation.finish()
        await controller.waitForCompletion()

        #expect(await controller.state == .idle)
        #expect(await local.privacyModes == [true])
        #expect(await cloud.reads == 0)
        #expect(await inserter.texts == ["Recorded decision."])
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))

        await controller.handle(.menuToggle, privacyMode: false)
        await controller.handle(.menuToggle, privacyMode: false)
        await controller.waitForCompletion()
        #expect(await controller.state == .idle)
        #expect(await cloud.privacyModes == [false])
    }

    @Test(.timeLimit(.minutes(1)))
    func privacyReroutesDictationWhenTheDownloadIsCancelled() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let provider = Provider()
        let inserter = Inserter(wavURL: audio.url)
        let selectionStarted = AsyncStream<Void>.makeStream()
        let cancelDownload = AsyncStream<Void>.makeStream()
        let warmups = Mutex<[Bool]>([])
        let controller = DictationController(audio: audio, textInserter: inserter, onListening: { isPrivate in
            warmups.withLock { $0.append(isPrivate) }
        }) { isPrivate in
            if isPrivate { return STTDispatcher(provider: provider) }
            selectionStarted.continuation.yield(())
            var download = cancelDownload.stream.makeAsyncIterator()
            _ = await download.next()
            throw CancellationError()
        }

        await controller.handle(.menuToggle, privacyMode: false)
        #expect(await controller.state == .listening)
        #expect(warmups.withLock { $0 } == [false])
        await controller.handle(.menuToggle, privacyMode: false)
        var selection = selectionStarted.stream.makeAsyncIterator()
        _ = await selection.next()
        await controller.privacyModeEnabled()
        cancelDownload.continuation.finish()
        await controller.waitForCompletion()

        #expect(await controller.state == .idle)
        #expect(await provider.privacyModes == [true])
        #expect(await inserter.texts == ["Recorded decision."])
    }

    @Test(.timeLimit(.minutes(1)))
    func enablingPrivacyCancelsAnInFlightCloudTranscription() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let cloud = WaitingCloud()
        let inserter = Inserter(wavURL: audio.url)
        let controller = DictationController(audio: audio, textInserter: inserter) { _ in
            STTDispatcher(provider: cloud)
        }
        var started = cloud.started.makeAsyncIterator()
        await controller.handle(.hotkeyPressed, privacyMode: false)
        await controller.handle(.hotkeyPressed, privacyMode: false)
        _ = await started.next()
        await controller.privacyModeEnabled()
        await controller.waitForCompletion()
        #expect(await controller.state == .error("Privacy Mode stopped cloud dictation. Dictate again to use Parakeet Ultra."))
        #expect(await inserter.texts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))
    }

    @Test
    func inactiveDictationCapturerReportsZeroLevel() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = AudioEngineDictationCapturer(paths: try fixture.make())
        #expect(await audio.takeLevel() == 0)
    }

    @Test
    func speechGateDistinguishesSilenceAcrossDrainBoundaries() {
        var gate = PCM16SpeechGate()
        gate.append(Array(repeating: 0, count: 640))
        #expect(!gate.hasSpeech)
        gate.append(Array(repeating: 1_024, count: 160))
        gate.append(Array(repeating: 1_024, count: 160))
        #expect(gate.hasSpeech)
    }

    @Test
    func removesAudioWhenTranscriptionFails() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let audio = Audio(paths: try fixture.make())
        let provider = Provider(cloud: true, fails: true)
        let inserter = Inserter(wavURL: audio.url)
        let controller = DictationController(audio: audio, textInserter: inserter) { _ in
            STTDispatcher(provider: provider)
        }
        await controller.handle(.menuToggle, privacyMode: false)
        await controller.handle(.menuToggle, privacyMode: false)
        await controller.waitForCompletion()

        #expect(await controller.state == .error("Dictation could not finish. Check the microphone and speech engine."))
        #expect(await provider.privacyModes == [false])
        #expect(await provider.reads == 1)
        #expect(await inserter.texts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: audio.url.path))

        let failure = await controller.state
        await controller.dismissError("Older error")
        #expect(await controller.state == failure)
        await controller.dismissError("Dictation could not finish. Check the microphone and speech engine.")
        #expect(await controller.state == .idle)
    }

    @Test
    func silenceSkipsTranscriptionAndWhitespaceSkipsInsertion() async throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        for speech in [false, true] {
            let audio = Audio(paths: paths, speech: speech)
            let provider = Provider(text: " \n\t ")
            let inserter = Inserter(wavURL: audio.url)
            let controller = DictationController(audio: audio, textInserter: inserter) { _ in
                STTDispatcher(provider: provider)
            }
            await controller.handle(.hotkeyPressed, privacyMode: false)
            await controller.handle(.hotkeyReleased, privacyMode: false)
            #expect(await controller.state == .listening)
            await controller.handle(.hotkeyPressed, privacyMode: false)
            await controller.waitForCompletion()

            #expect(await controller.state == .idle)
            #expect(await provider.reads == (speech ? 1 : 0))
            #expect(await inserter.texts.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: audio.url.path))
        }
    }

    @Test
    @MainActor
    func restoresAllClipboardItemsAfterPasteUnlessOwnershipChanges() async throws {
        for userCopied in [false, true] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let first = NSPasteboardItem()
            let rtf = Data(#"{\rtf1\ansi Prior text}"#.utf8)
            let firstString = first.setString("Prior text", forType: .string)
            let firstRTF = first.setData(rtf, forType: .rtf)
            let second = NSPasteboardItem()
            let secondString = second.setString("Second item", forType: .string)
            #expect(firstString && firstRTF && secondString)
            let seeded = board.writeObjects([first, second])
            try #require(seeded)
            var didPaste = false
            let inserter = PasteboardTextInserter(pasteboard: board, preparePaste: {
                {
                    #expect(board.string(forType: .string) == "Dictated text")
                    didPaste = true
                }
            }, waitForPaste: {
                if userCopied {
                    board.clearContents()
                    let replaced = board.setString("New copy", forType: .string)
                    #expect(replaced)
                }
            })
            try await inserter.insert("Dictated text")
            #expect(didPaste)
            let result = try #require(board.pasteboardItems)
            if userCopied {
                #expect(result.count == 1)
                #expect(result.first?.string(forType: .string) == "New copy")
            } else {
                try #require(result.count == 2)
                #expect(result[0].string(forType: .string) == "Prior text")
                #expect(result[0].data(forType: .rtf) == rtf)
                #expect(result[1].string(forType: .string) == "Second item")
            }
        }
    }

    @Test
    @MainActor
    func skipsUnavailablePasteboardDataAndMarksTemporaryDictation() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let provider = EmptyPasteboardProvider()
        let promised = NSPasteboard.PasteboardType("org.listen.tests.PromisedType")
        let item = NSPasteboardItem()
        let seededText = item.setString("Prior text", forType: .string)
        let seededPromise = item.setDataProvider(provider, forTypes: [promised])
        let seeded = board.writeObjects([item])
        try #require(seededText && seededPromise && seeded)
        let original = try #require(board.pasteboardItems?.first)
        try #require(original.types.contains(promised))
        #expect(original.data(forType: promised) == nil)

        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let autoGenerated = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
        var didPaste = false
        let inserter = PasteboardTextInserter(pasteboard: board, preparePaste: {
            {
                let temporary = board.pasteboardItems?.first
                #expect(temporary?.string(forType: .string) == "Dictated text")
                #expect(temporary?.types.contains(transient) == true)
                #expect(temporary?.types.contains(autoGenerated) == true)
                didPaste = true
            }
        }, waitForPaste: {})
        try await inserter.insert("Dictated text")
        #expect(didPaste)
        let restored = try #require(board.pasteboardItems?.first)
        #expect(restored.types == [.string])
        #expect(restored.string(forType: .string) == "Prior text")
    }

    @Test
    @MainActor
    func missingAccessibilityDoesNotTouchClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let seeded = board.setString("Prior text", forType: .string)
        try #require(seeded)
        let before = board.changeCount
        let inserter = PasteboardTextInserter(pasteboard: board, preparePaste: {
            throw TextInsertionError.accessibilityRequired
        }, waitForPaste: {})
        do {
            try await inserter.insert("Dictated text")
            Issue.record("Expected an Accessibility error")
        } catch {
            #expect(error as? TextInsertionError == .accessibilityRequired)
        }
        #expect(board.changeCount == before)
        #expect(board.string(forType: .string) == "Prior text")
    }
}
