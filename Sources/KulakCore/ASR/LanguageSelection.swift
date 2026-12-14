import Foundation
import CWhisper

/// The set of languages a meeting is allowed to be in.
///
/// Whisper's language detector is an argmax over all 99 languages it knows. On a
/// two-second "hmm", a laugh or an "okay" the winner is effectively random, and once a
/// chunk is decoded with that winner pinned the decoder writes in that language's
/// script. A 1.14 hour Turkish/English meeting came back with three Japanese segments,
/// two Chinese, two Welsh and one Russian, one of them at 0.99 confidence.
///
/// The fix is not to filter the output but to narrow the question: the user says which
/// languages the meeting is in, and detection only ever chooses among those.
///
/// The order of `codes` is display order, not priority. Detection ranks by probability.
public struct LanguageSelection: Codable, Equatable, Sendable {

    /// ISO 639-1 codes as Whisper spells them, in display order, e.g. ["tr", "en"].
    /// Never empty: an empty set would leave the detector with nothing to choose from.
    public var codes: [String]

    /// Turkish plus English. The author's meetings switch between the two inside one
    /// sentence; German is a deliberate opt-in rather than a standing cost.
    public static let `default` = LanguageSelection(codes: ["tr", "en"])

    /// Every language Whisper knows, with the three this app is built around first.
    ///
    /// Names are English (the app's UI language) except for the first three, which are
    /// endonyms because that is how a bilingual user reads a language picker.
    public static let catalog: [(code: String, name: String)] = {
        let leading: [(code: String, name: String)] = [
            (code: "tr", name: "Türkçe"),
            (code: "en", name: "English"),
            (code: "de", name: "Deutsch")
        ]
        var seen = Set(leading.map(\.code))
        var rest: [(code: String, name: String)] = []
        let maxID = Int(whisper_lang_max_id())
        guard maxID >= 0 else { return leading }
        for id in 0...maxID {
            guard let raw = whisper_lang_str(Int32(id)) else { continue }
            let code = String(cString: raw)
            guard !code.isEmpty, !seen.contains(code) else { continue }
            seen.insert(code)
            rest.append((code: code, name: englishName(for: code)))
        }
        return leading + rest.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }()

    private static let catalogCodes: Set<String> = Set(catalog.map(\.code))

    /// One language means nothing to detect: the decoder is simply pinned.
    public var isSingle: Bool { codes.count == 1 }

    /// The set detection and the script check work against.
    public var allowed: Set<String> { Set(codes) }

    /// The form written to UserDefaults (key "languages") and to
    /// `Transcript.languageMode`, e.g. "tr,en".
    public var storageString: String { codes.joined(separator: ",") }

    /// Display names in the same order as `codes`, e.g. "Türkçe, English".
    public var displayName: String {
        codes.map { Self.name(for: $0) }.joined(separator: ", ")
    }

    /// Codes that are not languages Whisper knows. Callers validate before recording so
    /// a typo fails at the command line instead of halfway through a meeting.
    public var unknownCodes: [String] { codes.filter { !Self.isKnown($0) } }

    public init(codes: [String]) {
        var normalised: [String] = []
        var seen = Set<String>()
        for raw in codes {
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !code.isEmpty, !seen.contains(code) else { continue }
            seen.insert(code)
            normalised.append(code)
        }
        // Falling back keeps the invariant that there is always something to detect
        // among, so no caller has to handle an empty allowed set.
        self.codes = normalised.isEmpty ? ["tr", "en"] : normalised
    }

    /// Parse the stored form. Accepts "auto" (the pre-v2 value, which meant "all 99
    /// languages" and is migrated to the default set), "tr", "tr,en" and "tr, en".
    public init(storageString: String) {
        let trimmed = storageString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "auto" {
            self = .default
            return
        }
        self.init(codes: trimmed.components(separatedBy: ","))
    }

    // MARK: - Catalog lookups

    public static func isKnown(_ code: String) -> Bool {
        catalogCodes.contains(code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Display name for a code, falling back to the code itself so an unexpected
    /// language never renders as an empty string in an export.
    public static func name(for code: String?) -> String {
        guard let code, !code.isEmpty else { return "Unknown" }
        let key = code.lowercased()
        if let hit = catalog.first(where: { $0.code == key }) { return hit.name }
        return englishName(for: key)
    }

    private static func englishName(for code: String) -> String {
        Locale(identifier: "en_US").localizedString(forLanguageCode: code)?.capitalized
            ?? code.uppercased()
    }
}
