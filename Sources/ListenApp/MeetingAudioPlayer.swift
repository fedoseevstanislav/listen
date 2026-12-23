import AVFoundation
import ListenCore
import Observation

struct MeetingAudioSelection {
    let track: AudioTrack
    let startSec: Double
    let endSec: Double
}

enum VoiceSampleTarget: Hashable {
    case me
    case person(String)
    case newPerson
}

@MainActor @Observable
final class AudioSampleDraft {
    var track: AudioTrack
    var startSec = 0.0
    var endSec = 0.0
    var target: VoiceSampleTarget
    var name = ""
    var showingTargetPicker = false
    let targetPickerState = SpeakerPickerState()

    init(track: AudioTrack, target: VoiceSampleTarget = .me) {
        self.track = track
        self.target = target
    }

    var selection: MeetingAudioSelection { .init(track: track, startSec: startSec, endSec: endSec) }
}

@MainActor @Observable
final class MeetingAudioPlayer {
    private(set) var currentTime = 0.0
    private(set) var duration = 0.0
    private(set) var isPlaying = false
    private(set) var activeParagraphID: String?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var loadedURL: URL?
    @ObservationIgnored private var stopAtSec: Double?
    @ObservationIgnored private var polling: Task<Void, Never>?

    deinit { polling?.cancel() }

    func load(url: URL) throws {
        guard loadedURL != url else { return }
        unload()
        let player = try AVAudioPlayer(contentsOf: url)
        self.player = player
        loadedURL = url
        duration = player.duration
    }

    func playClip(url: URL, startSec: Double, endSec: Double, paragraphID: String? = nil) throws {
        try load(url: url)
        guard let player, startSec.isFinite, endSec.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        let start = min(max(0, startSec), duration)
        let end = min(max(0, endSec), duration)
        stop()
        guard start < end else { throw CocoaError(.fileReadCorruptFile) }
        player.currentTime = start
        currentTime = start
        stopAtSec = end
        activeParagraphID = paragraphID
        try startPlayback(player)
    }

    func togglePlayPause() throws {
        guard let player else { return }
        if isPlaying {
            player.pause()
            currentTime = player.currentTime
            stopPolling()
        } else {
            if currentTime >= duration { seek(to: 0) }
            try startPlayback(player)
        }
    }

    func seek(to seconds: Double) {
        guard let player, seconds.isFinite else { return }
        stopAtSec = nil
        activeParagraphID = nil
        currentTime = min(max(0, seconds), duration)
        player.currentTime = currentTime
    }

    func stop() {
        player?.stop()
        seek(to: 0)
        stopPolling()
    }

    func unload() {
        stop()
        player = nil
        loadedURL = nil
        duration = 0
    }

    private func startPlayback(_ player: AVAudioPlayer) throws {
        guard player.play() else {
            stop()
            throw CocoaError(.fileReadUnknown)
        }
        isPlaying = true
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(60), tolerance: .milliseconds(15)) } catch { return }
                guard let self, self.updatePosition() else { return }
            }
        }
    }

    private func updatePosition() -> Bool {
        guard let player else { return false }
        let end = stopAtSec ?? duration
        if player.isPlaying && player.currentTime < end {
            currentTime = player.currentTime
            return true
        }
        player.stop()
        seek(to: end)
        stopPolling()
        return false
    }

    private func stopPolling() {
        polling?.cancel()
        polling = nil
        isPlaying = false
    }
}
