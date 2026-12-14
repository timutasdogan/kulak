import Foundation

/// Word and character error rate, for measuring transcription quality against a
/// known reference rather than eyeballing it.
///
/// Turkish is agglutinative: one suffix wrong turns a whole word wrong, so WER
/// punishes it harder than it punishes English for the same amount of real error.
/// Character error rate is reported alongside for that reason, and the two should
/// be read together rather than WER alone.
public enum TextMetrics {

    public struct Score: Sendable, Codable {
        public let substitutions: Int
        public let deletions: Int
        public let insertions: Int
        public let referenceLength: Int

        public var errors: Int { substitutions + deletions + insertions }
        public var rate: Double { referenceLength > 0 ? Double(errors) / Double(referenceLength) : 0 }
        public var accuracy: Double { max(0, 1 - rate) }

        public var summary: String {
            String(format: "%.1f%% (S%d D%d I%d / %d)", rate * 100, substitutions, deletions, insertions, referenceLength)
        }
    }

    /// Normalisation applied to both sides before scoring: lowercase, strip
    /// punctuation, collapse whitespace. Deliberately does NOT strip diacritics,
    /// because getting "öğrenci" rather than "ogrenci" is part of being correct.
    public static func normalise(_ s: String) -> String {
        let lowered = s.lowercased(with: Locale(identifier: "en_US_POSIX"))
        let stripped = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) { return Character(scalar) }
            // Keep the apostrophe: Turkish uses it for proper-noun suffixes ("Japonya'yı").
            if scalar == "'" || scalar == "\u{2019}" { return "'" }
            return " "
        }
        return String(stripped)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    public static func words(_ s: String) -> [String] {
        normalise(s).split(separator: " ").map(String.init)
    }

    /// Word error rate.
    public static func wer(reference: String, hypothesis: String) -> Score {
        align(words(reference), words(hypothesis))
    }

    /// Character error rate, computed on the normalised text with spaces removed.
    public static func cer(reference: String, hypothesis: String) -> Score {
        let r = normalise(reference).replacingOccurrences(of: " ", with: "").map(String.init)
        let h = normalise(hypothesis).replacingOccurrences(of: " ", with: "").map(String.init)
        return align(r, h)
    }

    /// Levenshtein alignment with edit-type accounting, in O(n) memory.
    public static func align(_ reference: [String], _ hypothesis: [String]) -> Score {
        let n = reference.count, m = hypothesis.count
        if n == 0 { return Score(substitutions: 0, deletions: 0, insertions: m, referenceLength: 0) }
        if m == 0 { return Score(substitutions: 0, deletions: n, insertions: 0, referenceLength: n) }

        // Each cell tracks cost plus how that cost was reached.
        struct Cell { var cost = 0; var sub = 0; var del = 0; var ins = 0 }
        var previous = [Cell](repeating: Cell(), count: m + 1)
        var current = [Cell](repeating: Cell(), count: m + 1)

        for j in 0...m { previous[j] = Cell(cost: j, sub: 0, del: 0, ins: j) }

        for i in 1...n {
            current[0] = Cell(cost: i, sub: 0, del: i, ins: 0)
            for j in 1...m {
                if reference[i - 1] == hypothesis[j - 1] {
                    current[j] = previous[j - 1]
                } else {
                    let subCost = previous[j - 1].cost + 1
                    let delCost = previous[j].cost + 1
                    let insCost = current[j - 1].cost + 1
                    let best = min(subCost, delCost, insCost)
                    if best == subCost {
                        var c = previous[j - 1]; c.cost = best; c.sub += 1; current[j] = c
                    } else if best == delCost {
                        var c = previous[j]; c.cost = best; c.del += 1; current[j] = c
                    } else {
                        var c = current[j - 1]; c.cost = best; c.ins += 1; current[j] = c
                    }
                }
            }
            swap(&previous, &current)
        }
        let final = previous[m]
        return Score(substitutions: final.sub, deletions: final.del, insertions: final.ins, referenceLength: n)
    }

    /// Aggregate several scores the way WER is meant to be aggregated: total errors
    /// over total reference length, not the mean of the per-clip rates. Averaging
    /// rates would let a four-word clip outweigh a forty-word one.
    public static func aggregate(_ scores: [Score]) -> Score {
        Score(substitutions: scores.reduce(0) { $0 + $1.substitutions },
              deletions: scores.reduce(0) { $0 + $1.deletions },
              insertions: scores.reduce(0) { $0 + $1.insertions },
              referenceLength: scores.reduce(0) { $0 + $1.referenceLength })
    }
}
