import Foundation

public enum TranscriptFormat: String, CaseIterable, Sendable {
    case markdown = "md"
    case srt
    case vtt
    case text = "txt"
    case json

    public var displayName: String {
        switch self {
        case .markdown: return "Markdown"
        case .srt: return "SubRip (.srt)"
        case .vtt: return "WebVTT (.vtt)"
        case .text: return "Plain text"
        case .json: return "JSON"
        }
    }
}

public enum TranscriptExporter {

    // MARK: - Time formatting

    /// 01:23:45,678 for SRT; the comma is part of the SRT spec.
    public static func srtTimestamp(_ t: TimeInterval) -> String {
        stamp(t, millisSeparator: ",")
    }

    /// 01:23:45.678 for WebVTT.
    public static func vttTimestamp(_ t: TimeInterval) -> String {
        stamp(t, millisSeparator: ".")
    }

    /// 1:23:45 or 23:45, for reading rather than for machines.
    public static func humanTimestamp(_ t: TimeInterval) -> String {
        let total = max(0, Int(t.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private static func stamp(_ t: TimeInterval, millisSeparator: String) -> String {
        let clamped = max(0, t)
        let total = Int(clamped)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        let ms = Int(((clamped - Double(total)) * 1000).rounded())
        return String(format: "%02d:%02d:%02d\(millisSeparator)%03d", h, m, s, min(999, ms))
    }

    private static func humanDuration(_ t: TimeInterval) -> String {
        let total = max(0, Int(t.rounded()))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    /// One name per language, from the same catalog the settings picker reads, so a
    /// transcript header and the UI never disagree about what "tr" is called.
    public static func languageName(_ code: String?) -> String {
        LanguageSelection.name(for: code)
    }

    // MARK: - Export

    public static func export(_ transcript: Transcript, as format: TranscriptFormat) throws -> String {
        switch format {
        case .markdown: return markdown(transcript)
        case .srt: return srt(transcript)
        case .vtt: return vtt(transcript)
        case .text: return plainText(transcript)
        case .json: return try json(transcript)
        }
    }

    // MARK: - Markdown

    /// The format a human actually reads afterwards. Header carries the facts a reader
    /// needs to trust the rest: which model, which languages, who talked how much.
    public static func markdown(_ t: Transcript) -> String {
        var out = ""
        let df = DateFormatter()
        df.dateFormat = "EEEE, d MMMM yyyy 'at' HH:mm"
        df.locale = Locale(identifier: "en_GB")

        out += "# \(t.title)\n\n"
        out += "\(df.string(from: t.startedAt))"
        if t.duration > 0 { out += " · \(humanDuration(t.duration))" }
        out += "\n\n"

        let langs = t.languagesDetected
        if !langs.isEmpty {
            out += "**Languages:** " + langs.map(languageName).joined(separator: ", ") + "  \n"
        }
        if !t.model.isEmpty { out += "**Model:** \(t.model) (local, open source)  \n" }
        if let url = t.meetingURL { out += "**Meeting:** \(url)  \n" }

        let talk = t.talkTimeBySpeaker
        if talk.count > 1 {
            out += "**Talk time:** " + talk.map {
                "\($0.speaker) \(Int(($0.share * 100).rounded()))%"
            }.joined(separator: " · ") + "  \n"
        }

        let lowConfidence = t.segments.filter(\.isLowConfidence).count
        if lowConfidence > 0 {
            out += "\n> \(lowConfidence) passage\(lowConfidence == 1 ? "" : "s") came back with low confidence and are marked `⚠︎`. Check the audio before quoting them.\n"
        }

        out += "\n---\n\n"

        var lastSpeaker: String? = nil
        for seg in t.coalesced() {
            if seg.speaker != lastSpeaker {
                out += "\n**\(seg.speaker)** · `\(humanTimestamp(seg.start))`\n\n"
                lastSpeaker = seg.speaker
            }
            var line = seg.text
            if seg.isLowConfidence { line = "⚠︎ " + line }
            // Mark a language switch inline so a reader is not surprised by it.
            if langs.count > 1, let l = seg.language, l != langs.first {
                line += "  *(\(languageName(l)))*"
            }
            out += line + "\n"
        }

        out += "\n---\n\n"
        out += "*Transcribed locally by Kulak using open-source Whisper. No audio left this Mac.*\n"
        out += "*Machine transcription: verify names, numbers and any quote before relying on it.*\n"
        return out
    }

    // MARK: - Subtitles

    public static func srt(_ t: Transcript) -> String {
        var out = ""
        for (i, seg) in t.ordered.enumerated() where !seg.text.isEmpty {
            out += "\(i + 1)\n"
            out += "\(srtTimestamp(seg.start)) --> \(srtTimestamp(max(seg.end, seg.start + 0.1)))\n"
            out += "\(seg.speaker.isEmpty ? "" : "[\(seg.speaker)] ")\(seg.text)\n\n"
        }
        return out
    }

    public static func vtt(_ t: Transcript) -> String {
        var out = "WEBVTT\n\n"
        for (i, seg) in t.ordered.enumerated() where !seg.text.isEmpty {
            out += "\(i + 1)\n"
            out += "\(vttTimestamp(seg.start)) --> \(vttTimestamp(max(seg.end, seg.start + 0.1)))\n"
            out += "\(seg.speaker.isEmpty ? "" : "<v \(seg.speaker)>")\(seg.text)\n\n"
        }
        return out
    }

    // MARK: - Plain

    public static func plainText(_ t: Transcript) -> String {
        var out = "\(t.title)\n"
        out += String(repeating: "=", count: max(3, t.title.count)) + "\n\n"
        for seg in t.coalesced() where !seg.text.isEmpty {
            out += "[\(humanTimestamp(seg.start))] \(seg.speaker): \(seg.text)\n"
        }
        return out
    }

    // MARK: - JSON

    public static func json(_ t: Transcript) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(t)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Disk

    /// Write every requested format into one folder and return what was written.
    @discardableResult
    public static func writeAll(_ transcript: Transcript,
                                to directory: URL,
                                basename: String,
                                formats: [TranscriptFormat] = TranscriptFormat.allCases) throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var written: [URL] = []
        for format in formats {
            let url = directory.appendingPathComponent("\(basename).\(format.rawValue)")
            try export(transcript, as: format).write(to: url, atomically: true, encoding: .utf8)
            written.append(url)
        }
        return written
    }

    /// Filesystem-safe basename derived from the meeting title and date.
    public static func basename(for transcript: Transcript) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HHmm"
        let stamp = df.string(from: transcript.startedAt)
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let safeTitle = transcript.title
            .components(separatedBy: illegal).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = safeTitle.isEmpty ? "Meeting" : String(safeTitle.prefix(70))
        return "\(stamp) \(trimmed)"
    }
}
