import Foundation

/// Which side of the call a piece of speech came from.
/// The two audio streams are captured separately, so this is known for certain,
/// not inferred. Diarization only ever subdivides `.remote`.
public enum SpeakerChannel: String, Codable, Sendable, CaseIterable {
    case local          // the user's microphone
    case remote         // everyone else, arriving through the meeting audio
    case unknown
}

/// One utterance.
public struct TranscriptSegment: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    /// Seconds from the start of the recording.
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
    public var channel: SpeakerChannel
    /// Display name: "Me", "Speaker 1", or a name the user typed in.
    public var speaker: String
    /// ISO 639-1 code whisper detected for this segment ("tr", "en", "de").
    public var language: String?
    /// Mean token probability, 0...1. Low values are worth surfacing to the user.
    public var confidence: Double
    /// Whisper's own estimate that this window contained no speech.
    public var noSpeechProbability: Double
    /// Cluster index from diarization, before it is mapped to a display name.
    public var speakerCluster: Int?

    public init(id: UUID = UUID(),
                start: TimeInterval,
                end: TimeInterval,
                text: String,
                channel: SpeakerChannel = .unknown,
                speaker: String = "",
                language: String? = nil,
                confidence: Double = 1.0,
                noSpeechProbability: Double = 0.0,
                speakerCluster: Int? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
        self.channel = channel
        self.speaker = speaker
        self.language = language
        self.confidence = confidence
        self.noSpeechProbability = noSpeechProbability
        self.speakerCluster = speakerCluster
    }

    public var duration: TimeInterval { max(0, end - start) }

    /// Flagged in exports so the user knows where to double-check the audio.
    public var isLowConfidence: Bool { confidence < 0.55 }
}

/// A whole meeting.
public struct Transcript: Codable, Sendable {
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var segments: [TranscriptSegment]
    /// Model file name, so a transcript is reproducible later.
    public var model: String
    /// The languages the meeting was allowed to be in, as a
    /// `LanguageSelection.storageString`: "tr", "tr,en", "tr,en,de". Stays a String so
    /// transcripts written before v2 (which held "auto" | "tr" | "en" | "de") still
    /// decode; read it through `languages`.
    public var languageMode: String
    public var meetingURL: String?
    public var participants: [String]

    public init(title: String,
                startedAt: Date = Date(),
                endedAt: Date? = nil,
                segments: [TranscriptSegment] = [],
                model: String = "",
                languageMode: String = "auto",
                meetingURL: String? = nil,
                participants: [String] = []) {
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.segments = segments
        self.model = model
        self.languageMode = languageMode
        self.meetingURL = meetingURL
        self.participants = participants
    }

    public var duration: TimeInterval {
        segments.map(\.end).max() ?? endedAt?.timeIntervalSince(startedAt) ?? 0
    }

    /// The language set behind `languageMode`. A pre-v2 "auto" reads back as the
    /// default tr+en, which is what "auto" was always meant to be doing.
    public var languages: LanguageSelection {
        LanguageSelection(storageString: languageMode)
    }

    /// Segments in wall-clock order, which is how a reader expects to see a conversation.
    public var ordered: [TranscriptSegment] {
        segments.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
    }

    /// Share of the talking each speaker did, by seconds. Useful and cheap.
    public var talkTimeBySpeaker: [(speaker: String, seconds: TimeInterval, share: Double)] {
        var totals: [String: TimeInterval] = [:]
        for s in segments where !s.text.isEmpty {
            totals[s.speaker, default: 0] += s.duration
        }
        let grand = totals.values.reduce(0, +)
        return totals
            .map { (speaker: $0.key, seconds: $0.value, share: grand > 0 ? $0.value / grand : 0) }
            .sorted { $0.seconds > $1.seconds }
    }

    /// Every language that actually showed up, most-spoken first.
    public var languagesDetected: [String] {
        var totals: [String: TimeInterval] = [:]
        for s in segments { if let l = s.language { totals[l, default: 0] += s.duration } }
        return totals.sorted { $0.value > $1.value }.map(\.key)
    }

    /// Merge neighbouring segments from the same speaker so the export reads like
    /// a conversation instead of a subtitle file.
    public func coalesced(maxGap: TimeInterval = 1.2, maxDuration: TimeInterval = 45) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        for seg in ordered {
            guard var last = out.last else { out.append(seg); continue }
            let sameSpeaker = last.speaker == seg.speaker && last.channel == seg.channel
            let closeEnough = seg.start - last.end <= maxGap
            let stillShort = (seg.end - last.start) <= maxDuration
            let sameLanguage = last.language == seg.language
            if sameSpeaker && closeEnough && stillShort && sameLanguage {
                last.text = (last.text + " " + seg.text).trimmingCharacters(in: .whitespaces)
                last.end = seg.end
                let a = last.duration, b = seg.duration
                let total = max(a + b, 0.0001)
                last.confidence = (last.confidence * a + seg.confidence * b) / total
                out[out.count - 1] = last
            } else {
                out.append(seg)
            }
        }
        return out
    }
}
