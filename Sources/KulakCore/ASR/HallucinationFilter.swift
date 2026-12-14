import Foundation

/// Whisper was trained on a lot of scraped subtitles, so when it is fed silence or
/// noise it tends to emit the boilerplate that lives at the end of YouTube videos.
/// This is not a hypothetical: Turkish audio reliably produces "Altyazı M.K." and
/// German produces ZDF/Amara subtitle credits during pauses.
///
/// Everything here is a text-level safety net that runs *after* VAD and the
/// no-speech threshold have already done the heavy lifting.
public enum HallucinationFilter {

    /// Phrases that are almost never real meeting speech. Matched case- and
    /// punctuation-insensitively against the whole segment.
    public static let knownPhrases: [String] = [
        // Turkish
        "altyazi m.k.", "altyazi m k", "altyazi mk",
        "abone olmayi unutmayin",
        "bizi izlediginiz icin tesekkur ederiz",
        "bizi izlediginiz icin tesekkurler",
        "izlediginiz icin tesekkurler",
        "altyazi ve ceviri",
        "bu videoyu begendiyseniz",
        "kanalima abone olun",
        "sonraki videoda gorusmek uzere",
        "bir sonraki videoda gorusmek uzere",
        "begenmeyi unutmayin",
        // German
        "untertitel der amara.org-community",
        "untertitel der amara org community",
        "untertitelung des zdf fur funk",
        "untertitel im auftrag des zdf",
        "untertitelung im auftrag des zdf",
        "vielen dank furs zuschauen",
        "vielen dank fur ihre aufmerksamkeit",
        "das war's fur heute",
        "mehr infos auf www.ndr.de",
        "copyright wdr",
        "bis zum nachsten mal",
        "danke furs zuschauen",
        // English
        "thanks for watching",
        "thank you for watching",
        "thanks for watching!",
        "please subscribe to my channel",
        "subtitles by the amara.org community",
        "subscribe to my channel",
        "see you in the next video",
        "don't forget to subscribe",
        "transcription by castingwords",
        "www.mooji.org",
        "thank you for listening",
        "thanks for listening",
        "see you next time",
        // Japanese, Chinese, Korean
        "ありがとうございました",
        "ご視聴ありがとうございました",
        "谢谢观看",
        "시청해 주셔서 감사합니다",
        // Short subtitle credit markers (< 8 chars when compacted)
        "napisy",
        "titulky",
        "字幕",
        "자막",
        // Cross-language non-speech markers
        "[music]", "[applause]", "[laughter]", "(music)", "(applause)",
        "[musik]", "(musik)", "[muzik]", "(muzik)",
        "\u{266a}", "\u{266b}",
    ]

    /// Letters that Unicode diacritic folding does NOT flatten, because they are
    /// separate letters rather than a base plus an accent.
    ///
    /// Turkish dotless "ı" (U+0131) and dotted "İ" (U+0130) are the ones that matter
    /// here: without this map, "Altyazı M.K." folds to "altyazı m.k." and never matches
    /// the blocklist entry "altyazi m.k.", so the single most common Turkish
    /// hallucination sails straight through.
    static let letterFolds: [Character: String] = [
        "ı": "i", "İ": "i", "I": "i",
        "ß": "ss",
        "æ": "ae", "Æ": "ae",
        "ø": "o", "Ø": "o",
        "đ": "d", "Đ": "d",
        "ł": "l", "Ł": "l",
    ]

    /// Normalise for comparison: lowercase, strip diacritics so "Altyazı" matches
    /// "altyazi", collapse whitespace, drop most punctuation.
    public static func normalise(_ s: String) -> String {
        let preFolded = String(s.flatMap { ch -> [Character] in
            if let replacement = letterFolds[ch] { return Array(replacement) }
            return [ch]
        })
        let folded = preFolded.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let allowed = folded.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) { return Character(scalar) }
            if scalar == "." || scalar == "[" || scalar == "]" || scalar == "(" || scalar == ")" { return Character(scalar) }
            if scalar == "\u{266a}" || scalar == "\u{266b}" { return Character(scalar) }
            return " "
        }
        return String(allowed)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Fragments that make a segment boilerplate no matter where they appear or what
    /// language wrapped them.
    ///
    /// Whisper misidentifies the language of noise, so the same subtitle credit comes
    /// back in whatever language it guessed. Room tone in testing produced the Swedish
    /// "Undertexter av Amara.org-gemenskapen". Matching the stable fragment covers every
    /// translation of it at once instead of chasing them one by one.
    public static let universalMarkers: [String] = [
        "amara.org",
        "amaraorg",
        "castingwords",
        "zdf fur funk",
        "opensubtitles",
        "subscene",
        "addic7ed",
        "napisy",
        "titlovi",
        "dimatorzok",
        "qtss",
        "teksting av",
        "nicolai winther",
        "undertekster",
        "undertexter",
        "tekstet av",
        "sous-titres",
        "sous-titrage",
        "subtitulos",
        "legendas",
        "субтитры",
        "altyazi ceviri",
    ]

    /// Normalised, then stripped of every space and full stop. Used so that
    /// "Altyazı M.K.", "altyazi m k" and "altyazi mk" all reduce to one string.
    public static func compact(_ s: String) -> String {
        normalise(s).filter { $0 != " " && $0 != "." }
    }

    /// True if this segment looks like model boilerplate rather than something a
    /// person in the meeting said.
    public static func isLikelyHallucination(_ text: String,
                                             language: String? = nil,
                                             duration: TimeInterval = 0) -> Bool {
        let n = normalise(text)
        guard !n.isEmpty else { return true }

        // Language-agnostic markers first: these are decisive wherever they appear.
        let flattened = compact(text)
        for marker in universalMarkers where flattened.contains(compact(marker)) {
            return true
        }

        // Whisper spells the same boilerplate several ways: "Altyazı M.K.",
        // "altyazi m.k", "Altyazı M.K" and so on. Compare with all punctuation and
        // spacing removed as well, so one blocklist entry covers every variant.
        let nCompact = compact(text)

        for phrase in knownPhrases {
            let p = normalise(phrase)
            guard !p.isEmpty else { continue }
            if n == p { return true }
            // Boilerplate is usually the whole segment, so only treat a substring hit
            // as a hallucination when it dominates the text.
            if n.contains(p) && Double(p.count) / Double(n.count) > 0.6 { return true }

            let pCompact = compact(phrase)
            // Require some length before matching on the compacted form, otherwise a
            // short entry would swallow innocent speech.
            guard pCompact.count >= 8 else { continue }
            if nCompact == pCompact { return true }
            if nCompact.contains(pCompact) && Double(pCompact.count) / Double(nCompact.count) > 0.6 { return true }
        }

        if isRepetitionLoop(n) { return true }

        // An implausible speaking rate over a real duration means the decoder ran
        // away. 25 characters/second is far past human speech in any of our languages.
        if duration >= 1.0 {
            let rate = Double(n.count) / duration
            if rate > 25 { return true }
        }
        return false
    }

    /// Detect the classic decoder loop: the same short token sequence repeated.
    /// e.g. "yeah yeah yeah yeah yeah yeah" or "la la la la la la".
    public static func isRepetitionLoop(_ normalised: String, minRepeats: Int = 6) -> Bool {
        let words = normalised.split(separator: " ").map(String.init)
        guard words.count >= minRepeats else { return false }

        // Try n-gram lengths 1...4 and see if one tiles most of the segment.
        for n in 1...4 {
            guard words.count >= n * minRepeats else { continue }
            let gram = Array(words[0..<n])
            var repeats = 0
            var i = 0
            while i + n <= words.count && Array(words[i..<(i+n)]) == gram {
                repeats += 1
                i += n
            }
            if repeats >= minRepeats && Double(i) / Double(words.count) > 0.8 { return true }
        }

        // Also catch a dominant repeated word anywhere in the segment.
        var counts: [String: Int] = [:]
        for w in words { counts[w, default: 0] += 1 }
        if let (_, top) = counts.max(by: { $0.value < $1.value }),
           words.count >= 10, Double(top) / Double(words.count) > 0.75 {
            return true
        }
        return false
    }
}
