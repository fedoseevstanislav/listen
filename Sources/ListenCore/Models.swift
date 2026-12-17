import Foundation

public struct MeetingID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let description: String

    public init() {
        description = UUID().uuidString.lowercased()
    }

    public init?(rawValue: String) {
        guard let uuid = UUID(uuidString: rawValue),
              rawValue == uuid.uuidString.lowercased(),
              rawValue[rawValue.index(rawValue.startIndex, offsetBy: 14)] == "4",
              "89ab".contains(rawValue[rawValue.index(rawValue.startIndex, offsetBy: 19)])
        else { return nil }
        description = rawValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let id = Self(rawValue: value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected a lowercase UUID v4.")
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public enum CaptureMode: String, Codable, CaseIterable, Sendable {
    case onlineSolo = "online_solo"
    case onlineSharedMic = "online_shared_mic"
    case offlineRoom = "offline_room"

    public func permits(_ track: AudioTrack) -> Bool {
        self != .offlineRoom || track == .mic
    }

    public func needsDiarization(on track: AudioTrack) -> Bool {
        permits(track) && !(self == .onlineSolo && track == .mic)
    }

    public var isSharedMicrophone: Bool {
        self != .onlineSolo
    }

    public static func defaultForRecording(sharedMicrophoneRoom: Bool, hasActiveCall: Bool) -> Self {
        (sharedMicrophoneRoom || !hasActiveCall) ? .onlineSharedMic : .onlineSolo
    }
}

public enum MeetingStatus: String, Codable, Sendable {
    case recording, finalizing, final, failed
}

public enum SpeakerSource: String, Codable, Sendable {
    case trackDefault = "track_default"
    case diarizer, voiceprint
    case zoomAX = "zoom_ax"
    case calendarAttendee = "calendar_attendee"
    case manual
}

public enum AudioTrack: String, Codable, CaseIterable, Sendable {
    case mic, system, mixed
}

public enum MeetingTitleSource: String, Codable, Sendable {
    case placeholder, calendar, manual, automatic
}

public struct MeetingManifest: Codable, Sendable {
    public private(set) var schemaVersion = 1
    public let meetingID: MeetingID
    public internal(set) var title: String
    public internal(set) var titleSource: MeetingTitleSource?
    public let calendarEventID: String?
    public let calendarAttendeeNames: [String]?
    public let startedAt: Date
    public internal(set) var endedAt: Date?
    public let privacyMode: Bool
    public internal(set) var status: MeetingStatus
    public internal(set) var captureMode: CaptureMode
    public let sttEngine: String
    public internal(set) var speechModelUsed: String?
    public internal(set) var participants: [String]
    var speakerRevisionThrough: Int?
    public internal(set) var revision: Int
    public internal(set) var heartbeatAt: Date

    init(id: MeetingID, title: String, startedAt: Date, privacyMode: Bool, captureMode: CaptureMode,
         sttEngine: String, participants: [String], titleSource: MeetingTitleSource? = nil,
         calendarEventID: String? = nil) {
        meetingID = id
        self.title = title
        self.titleSource = titleSource
        self.calendarEventID = calendarEventID
        calendarAttendeeNames = calendarEventID != nil && !participants.isEmpty ? participants : nil
        self.startedAt = startedAt
        endedAt = nil
        self.privacyMode = privacyMode
        status = .recording
        self.captureMode = captureMode
        self.sttEngine = sttEngine
        self.participants = participants
        revision = 1
        heartbeatAt = startedAt
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case meetingID = "meeting_id"
        case title
        case titleSource = "title_source"
        case calendarEventID = "calendar_event_id"
        case calendarAttendeeNames = "calendar_attendee_names"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case privacyMode = "privacy_mode"
        case status
        case captureMode = "capture_mode"
        case sttEngine = "stt_engine"
        case speechModelUsed = "speech_model_used"
        case participants, revision
        case speakerRevisionThrough = "speaker_revision_through"
        case heartbeatAt = "heartbeat_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(meetingID, forKey: .meetingID)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(titleSource, forKey: .titleSource)
        try container.encodeIfPresent(calendarEventID, forKey: .calendarEventID)
        try container.encodeIfPresent(calendarAttendeeNames, forKey: .calendarAttendeeNames)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(endedAt, forKey: .endedAt)
        try container.encode(privacyMode, forKey: .privacyMode)
        try container.encode(status, forKey: .status)
        try container.encode(captureMode, forKey: .captureMode)
        try container.encode(sttEngine, forKey: .sttEngine)
        try container.encodeIfPresent(speechModelUsed, forKey: .speechModelUsed)
        try container.encode(participants, forKey: .participants)
        try container.encodeIfPresent(speakerRevisionThrough, forKey: .speakerRevisionThrough)
        try container.encode(revision, forKey: .revision)
        try container.encode(heartbeatAt, forKey: .heartbeatAt)
    }
}

public struct TranscriptWord: Codable, Equatable, Sendable {
    public let startSec: Double
    public let endSec: Double
    public let text: String

    public init(startSec: Double, endSec: Double, text: String) {
        self.startSec = startSec
        self.endSec = endSec
        self.text = text
    }

    public init(text: String, startSec: Double, endSec: Double) {
        self.init(startSec: startSec, endSec: endSec, text: text)
    }

    enum CodingKeys: String, CodingKey {
        case startSec = "start_sec"
        case endSec = "end_sec"
        case text
    }
}

public struct TranscriptTurn: Codable, Equatable, Sendable {
    public let turnID: String
    public let isFinal: Bool
    public let startSec: Double
    public let endSec: Double
    public let track: AudioTrack
    public let speaker: String
    public let speakerSource: SpeakerSource
    public let speakerCluster: String?
    public let text: String
    public let words: [TranscriptWord]?

    public init(turnID: String = UUID().uuidString.lowercased(), isFinal: Bool = true,
                startSec: Double, endSec: Double, track: AudioTrack, speaker: String,
                speakerSource: SpeakerSource, text: String, speakerCluster: String? = nil,
                words: [TranscriptWord]? = nil) {
        self.turnID = turnID
        self.isFinal = isFinal
        self.startSec = startSec
        self.endSec = endSec
        self.track = track
        self.speaker = speaker
        self.speakerSource = speakerSource
        self.speakerCluster = speakerCluster
        self.text = text
        self.words = words
    }

    public var speakerGroup: String { speakerCluster ?? "\(track.rawValue):\(speaker)" }

    func assigningSpeaker(_ name: String, source: SpeakerSource, cluster: String?) -> Self {
        Self(turnID: turnID, isFinal: isFinal, startSec: startSec, endSec: endSec, track: track,
             speaker: name, speakerSource: source, text: text, speakerCluster: cluster, words: words)
    }

    func withID(_ id: String, isFinal: Bool) -> Self {
        Self(turnID: id, isFinal: isFinal, startSec: startSec, endSec: endSec, track: track,
             speaker: speaker, speakerSource: speakerSource, text: text, speakerCluster: speakerCluster, words: words)
    }

    func normalizingText() -> Self {
        let normalized = TranscriptTextFormatter.normalize(text)
        guard normalized != text else { return self }
        return Self(turnID: turnID, isFinal: isFinal, startSec: startSec, endSec: endSec, track: track,
                    speaker: speaker, speakerSource: speakerSource, text: normalized, speakerCluster: speakerCluster,
                    words: words)
    }

    func slice(words: [TranscriptWord], id: String) -> Self {
        Self(turnID: id, isFinal: isFinal, startSec: words[0].startSec, endSec: words[words.count - 1].endSec,
             track: track, speaker: speaker, speakerSource: speakerSource,
             text: TranscriptTextFormatter.normalize(words.map(\.text).joined(separator: " ")),
             speakerCluster: speakerCluster, words: words)
    }

    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case isFinal = "is_final"
        case startSec = "start_sec"
        case endSec = "end_sec"
        case track, speaker
        case speakerSource = "speaker_source"
        case speakerCluster = "speaker_cluster"
        case text, words
    }
}

public struct LiveEvent: Codable, Sendable {
    public enum Payload: Sendable {
        case start(Start)
        case turn(TranscriptTurn)
        case replaceTurns(TurnReplacement)
        case screenshot(Screenshot)
        case end(End)
        case resume
    }

    public struct TurnReplacement: Codable, Sendable {
        public let removedTurnIDs: [String]
        public let turns: [TranscriptTurn]
        let transcription: Bool?

        init(removedTurnIDs: [String], turns: [TranscriptTurn], transcription: Bool? = nil) {
            self.removedTurnIDs = removedTurnIDs
            self.turns = turns
            self.transcription = transcription
        }

        enum CodingKeys: String, CodingKey {
            case removedTurnIDs = "removed_turn_ids"
            case turns
            case transcription
        }
    }

    public struct Start: Codable, Sendable {
        public let meetingID: MeetingID
        public let title: String
        public let captureMode: CaptureMode
        public let sttEngine: String

        enum CodingKeys: String, CodingKey {
            case meetingID = "meeting_id"
            case title
            case captureMode = "capture_mode"
            case sttEngine = "stt_engine"
        }
    }

    public struct Screenshot: Codable, Sendable {
        public let path: String
        public let capturedAt: Date
        public let dhash: String
        public let appBundle: String

        enum CodingKeys: String, CodingKey {
            case path
            case capturedAt = "captured_at"
            case dhash
            case appBundle = "app_bundle"
        }
    }

    public struct End: Codable, Sendable {
        public let endedAt: Date
        public let totalTurns: Int
        public let status: MeetingStatus

        enum CodingKeys: String, CodingKey {
            case endedAt = "ended_at"
            case totalTurns = "total_turns"
            case status
        }
    }

    public let seq: Int
    public let ts: Date
    public let payload: Payload

    enum CodingKeys: String, CodingKey { case seq, ts, type }
    enum Kind: String, Codable {
        case start, turn, screenshot, end, resume
        case replaceTurns = "replace_turns"
    }

    init(seq: Int, ts: Date, payload: Payload) {
        self.seq = seq
        self.ts = ts
        self.payload = payload
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(Int.self, forKey: .seq)
        ts = try container.decode(Date.self, forKey: .ts)
        switch try container.decode(Kind.self, forKey: .type) {
        case .start: payload = .start(try Start(from: decoder))
        case .turn: payload = .turn(try TranscriptTurn(from: decoder))
        case .replaceTurns: payload = .replaceTurns(try TurnReplacement(from: decoder))
        case .screenshot: payload = .screenshot(try Screenshot(from: decoder))
        case .end: payload = .end(try End(from: decoder))
        case .resume: payload = .resume
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seq, forKey: .seq)
        try container.encode(ts, forKey: .ts)
        switch payload {
        case .start(let value):
            try container.encode(Kind.start, forKey: .type)
            try value.encode(to: encoder)
        case .turn(let value):
            try container.encode(Kind.turn, forKey: .type)
            try value.encode(to: encoder)
        case .replaceTurns(let value):
            try container.encode(Kind.replaceTurns, forKey: .type)
            try value.encode(to: encoder)
        case .screenshot(let value):
            try container.encode(Kind.screenshot, forKey: .type)
            try value.encode(to: encoder)
        case .end(let value):
            try container.encode(Kind.end, forKey: .type)
            try value.encode(to: encoder)
        case .resume:
            try container.encode(Kind.resume, forKey: .type)
        }
    }
}
