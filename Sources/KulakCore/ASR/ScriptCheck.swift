import Foundation

/// Rejects a segment by its writing system before anything else looks at it.
///
/// Restricting detection to the meeting's languages stops most of the drift, but not
/// all of it: whisper.cpp can still emit Japanese or Chinese characters inside a chunk
/// that was pinned to Turkish, because the decoder has the whole multilingual
/// vocabulary available no matter which language token starts the sequence. Text in a
/// script none of the allowed languages uses is not speech from this meeting, and that
/// judgement needs no model, no audio and no confidence threshold.
///
/// This is deliberately coarse. It answers one question — which alphabet is this
/// written in — and leaves everything else to the language detector.
public enum ScriptCheck {

    /// Writing systems the check can tell apart.
    ///
    /// `other` covers every alphabetic character outside the listed blocks (Bengali,
    /// Tamil, Georgian, Armenian, Ethiopic, Khmer…). Lumping them together is enough:
    /// the check only needs to know that such text is not written in a script any
    /// allowed language uses.
    public enum Script: String, Sendable, CaseIterable, Codable {
        case latin
        case cyrillic
        case cjk
        case arabic
        case greek
        case hebrew
        case thai
        case devanagari
        case hangul
        case kana
        case other

        /// Stable order for breaking a tie between two non-Latin scripts, so the same
        /// text always produces the same verdict.
        fileprivate var tieBreakRank: Int {
            switch self {
            case .cjk: return 0
            case .kana: return 1
            case .hangul: return 2
            case .cyrillic: return 3
            case .arabic: return 4
            case .greek: return 5
            case .hebrew: return 6
            case .thai: return 7
            case .devanagari: return 8
            case .other: return 9
            case .latin: return 10
            }
        }
    }

    // MARK: - Classification

    /// The script a single scalar belongs to, or nil when it carries no script at all.
    ///
    /// Digits, punctuation, whitespace, symbols and emoji are neutral: "2026", "?" and
    /// "%" appear identically in every language on the list.
    public static func script(of scalar: Unicode.Scalar) -> Script? {
        guard scalar.properties.isAlphabetic else { return nil }
        let v = scalar.value
        switch v {
        case 0x0041...0x005A, 0x0061...0x007A,        // ASCII letters
             0x00C0...0x024F,                          // Latin-1 Supplement, Extended-A/B
             0x0250...0x02AF,                          // IPA extensions
             0x1E00...0x1EFF,                          // Latin Extended Additional
             0x2C60...0x2C7F, 0xA720...0xA7FF:         // Latin Extended-C/D
            return .latin
        case 0x0370...0x03FF, 0x1F00...0x1FFF:         // Greek and Coptic, Greek Extended
            return .greek
        case 0x0400...0x052F, 0x2DE0...0x2DFF, 0xA640...0xA69F:
            return .cyrillic
        case 0x0590...0x05FF, 0xFB1D...0xFB4F:
            return .hebrew
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF,
             0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return .arabic
        case 0x0900...0x097F, 0xA8E0...0xA8FF:
            return .devanagari
        case 0x0E00...0x0E7F:
            return .thai
        case 0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F, 0xAC00...0xD7AF:
            return .hangul
        case 0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F:
            return .kana
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x2A6DF, 0x2A700...0x2EBEF, 0x2F800...0x2FA1F:
            return .cjk
        default:
            return .other
        }
    }

    /// The script most of the text is written in, or nil when it carries no letters at
    /// all (a segment of pure digits or punctuation is never rejected on script alone).
    ///
    /// A tie goes to the non-Latin script. Latin characters leak into every language as
    /// acronyms, brand names and loan words — "好嗎?OK" has two Han characters and two
    /// Latin ones and is unambiguously Chinese — whereas two Han characters never leak
    /// into Turkish.
    public static func dominantScript(of text: String) -> Script? {
        var counts: [Script: Int] = [:]
        for scalar in text.unicodeScalars {
            guard let s = script(of: scalar) else { continue }
            counts[s, default: 0] += 1
        }
        guard !counts.isEmpty else { return nil }
        return counts.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            return a.key.tieBreakRank < b.key.tieBreakRank
        }.first?.key
    }

    // MARK: - Language → script

    /// Languages whose text is not written in the Latin alphabet. Everything absent
    /// from this table is Latin, which is true for the great majority of Whisper's list
    /// and certainly for tr, en and de.
    ///
    /// Languages written in two scripts carry both, so a legitimate segment is never
    /// dropped for being in the alphabet its speakers actually used.
    private static let scriptsByLanguage: [String: Set<Script>] = [
        // Cyrillic
        "ru": [.cyrillic], "uk": [.cyrillic], "bg": [.cyrillic], "be": [.cyrillic],
        "mk": [.cyrillic], "tg": [.cyrillic], "ba": [.cyrillic], "tt": [.cyrillic],
        "sr": [.cyrillic, .latin], "kk": [.cyrillic, .latin], "mn": [.cyrillic, .latin],
        // East Asian
        "zh": [.cjk], "yue": [.cjk],
        "ja": [.kana, .cjk],
        "ko": [.hangul],
        // Arabic script
        "ar": [.arabic], "fa": [.arabic], "ur": [.arabic], "ps": [.arabic],
        "sd": [.arabic], "ug": [.arabic],
        // Others with a block of their own
        "el": [.greek],
        "he": [.hebrew], "yi": [.hebrew],
        "th": [.thai],
        "hi": [.devanagari], "ne": [.devanagari], "mr": [.devanagari], "sa": [.devanagari],
        // Scripts this check does not separate individually
        "bn": [.other], "as": [.other], "gu": [.other], "pa": [.other], "or": [.other],
        "ta": [.other], "te": [.other], "kn": [.other], "ml": [.other], "si": [.other],
        "my": [.other], "km": [.other], "lo": [.other], "bo": [.other], "dv": [.other],
        "ka": [.other], "hy": [.other], "am": [.other]
    ]

    /// The scripts a language is written in.
    public static func scripts(forLanguage code: String) -> Set<Script> {
        scriptsByLanguage[code.lowercased()] ?? [.latin]
    }

    /// The union of every script the allowed languages use.
    public static func scripts(forLanguages codes: Set<String>) -> Set<Script> {
        codes.reduce(into: Set<Script>()) { $0.formUnion(scripts(forLanguage: $1)) }
    }

    // MARK: - The check

    /// True when this text could have been written by someone speaking one of the
    /// allowed languages. An empty allowed set means no restriction was asked for.
    public static func isPlausible(_ text: String, allowedLanguages allowed: Set<String>) -> Bool {
        guard !allowed.isEmpty else { return true }
        guard let dominant = dominantScript(of: text) else { return true }
        return scripts(forLanguages: allowed).contains(dominant)
    }
}
