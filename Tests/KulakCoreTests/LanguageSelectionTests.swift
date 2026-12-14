import XCTest
@testable import KulakCore

/// The language set and the script check, with no model and no audio.
///
/// Every case here comes from a line that actually appeared in one of the author's
/// transcripts: three Japanese segments, two Chinese, two Welsh and one Russian inside
/// a 1.14 hour Turkish/English meeting.
final class LanguageSelectionTests: XCTestCase {

    // MARK: - LanguageSelection

    func testDefaultIsTurkishAndEnglish() {
        XCTAssertEqual(LanguageSelection.default.codes, ["tr", "en"])
        XCTAssertEqual(LanguageSelection.default.storageString, "tr,en")
        XCTAssertEqual(LanguageSelection.default.allowed, ["tr", "en"])
        XCTAssertFalse(LanguageSelection.default.isSingle)
    }

    func testCatalogLeadsWithTheThreeLanguagesThisAppIsFor() {
        let first = LanguageSelection.catalog.prefix(3)
        XCTAssertEqual(first.map(\.code), ["tr", "en", "de"])
        XCTAssertEqual(first.map(\.name), ["Türkçe", "English", "Deutsch"])
    }

    /// The picker has to offer every language Whisper can decode, not a curated three,
    /// or a user with a Spanish meeting has no way to say so.
    func testCatalogCoversEveryWhisperLanguage() {
        let codes = Set(LanguageSelection.catalog.map(\.code))
        XCTAssertGreaterThan(codes.count, 90, "only \(codes.count) languages in the catalog")
        for code in ["tr", "en", "de", "ja", "zh", "ru", "cy", "no", "fr", "ar"] {
            XCTAssertTrue(codes.contains(code), "\(code) missing from the catalog")
        }
        XCTAssertEqual(codes.count, LanguageSelection.catalog.count, "duplicate codes in the catalog")
    }

    func testCatalogNamesAreReadable() {
        XCTAssertEqual(LanguageSelection.name(for: "tr"), "Türkçe")
        XCTAssertEqual(LanguageSelection.name(for: "de"), "Deutsch")
        XCTAssertEqual(LanguageSelection.name(for: "ja"), "Japanese")
        XCTAssertEqual(LanguageSelection.name(for: nil), "Unknown")
        // An unknown code still renders as something rather than an empty string.
        XCTAssertFalse(LanguageSelection.name(for: "zzz").isEmpty)
    }

    func testStorageStringRoundTrip() {
        for text in ["tr", "tr,en", "tr,en,de", "en"] {
            XCTAssertEqual(LanguageSelection(storageString: text).storageString, text)
        }
    }

    /// "auto" is the pre-v2 stored value. It meant "all 99 languages", which is the bug;
    /// reading it back as the default set is the migration.
    func testStorageStringAcceptsAutoAndSloppyInput() {
        XCTAssertEqual(LanguageSelection(storageString: "auto"), .default)
        XCTAssertEqual(LanguageSelection(storageString: "AUTO"), .default)
        XCTAssertEqual(LanguageSelection(storageString: ""), .default)
        XCTAssertEqual(LanguageSelection(storageString: "   "), .default)
        XCTAssertEqual(LanguageSelection(storageString: "tr, en"), .default)
        XCTAssertEqual(LanguageSelection(storageString: " TR , En ").codes, ["tr", "en"])
        XCTAssertEqual(LanguageSelection(storageString: "tr,,en").codes, ["tr", "en"])
        XCTAssertEqual(LanguageSelection(storageString: "tr,tr,en").codes, ["tr", "en"],
                       "a repeated code must not appear twice in the picker or the set")
    }

    func testSingleLanguage() {
        let tr = LanguageSelection(storageString: "tr")
        XCTAssertTrue(tr.isSingle)
        XCTAssertEqual(tr.allowed, ["tr"])
    }

    /// An empty set would leave the detector with nothing to choose among, so the type
    /// refuses to hold one.
    func testEmptyFallsBackToTheDefault() {
        XCTAssertEqual(LanguageSelection(codes: []), .default)
        XCTAssertEqual(LanguageSelection(codes: ["", "  "]), .default)
    }

    func testUnknownCodesAreNamed() {
        XCTAssertEqual(LanguageSelection(storageString: "tr,en").unknownCodes, [])
        XCTAssertEqual(LanguageSelection(storageString: "tr,klingon").unknownCodes, ["klingon"])
    }

    func testCodableRoundTrip() throws {
        let original = LanguageSelection(storageString: "tr,en,de")
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(LanguageSelection.self, from: data), original)
    }

    func testDisplayName() {
        XCTAssertEqual(LanguageSelection(storageString: "tr,en").displayName, "Türkçe, English")
    }

    // MARK: - Transcript and exports

    func testTranscriptExposesItsLanguageSet() {
        XCTAssertEqual(Transcript(title: "t", languageMode: "tr,en").languages, .default)
        // Transcripts written before v2 still decode, and read back as the default.
        XCTAssertEqual(Transcript(title: "t", languageMode: "auto").languages, .default)
        XCTAssertEqual(Transcript(title: "t", languageMode: "de").languages.codes, ["de"])
    }

    func testExporterNamesLanguagesFromTheCatalog() {
        XCTAssertEqual(TranscriptExporter.languageName("tr"), "Türkçe")
        XCTAssertEqual(TranscriptExporter.languageName("en"), "English")
        XCTAssertEqual(TranscriptExporter.languageName("de"), "Deutsch")
        XCTAssertEqual(TranscriptExporter.languageName("ja"), "Japanese")
        XCTAssertEqual(TranscriptExporter.languageName(nil), "Unknown")
    }

    // MARK: - ScriptCheck: the lines that actually appeared

    func testForeignScriptSegmentsAreRejectedForATurkishEnglishMeeting() {
        let allowed: Set<String> = ["tr", "en"]
        // ja, 0.99, from "2026-09-03 1601 Meeting.json"
        XCTAssertFalse(ScriptCheck.isPlausible("ありがとうございました", allowedLanguages: allowed))
        // ru, 0.60, same transcript
        XCTAssertFalse(ScriptCheck.isPlausible("Да, мы уже об этом поговорили.", allowedLanguages: allowed))
        // zh, 0.93. Two Han characters against two Latin ones: the Han wins.
        XCTAssertFalse(ScriptCheck.isPlausible("好嗎?OK", allowedLanguages: allowed))
        XCTAssertFalse(ScriptCheck.isPlausible("おいー、びちょーのんびーのん", allowedLanguages: allowed))
    }

    func testRealTurkishAndEnglishSurvive() {
        let allowed: Set<String> = ["tr", "en"]
        XCTAssertTrue(ScriptCheck.isPlausible("O bir task.", allowedLanguages: allowed))
        XCTAssertTrue(ScriptCheck.isPlausible("Principle, values'ün ayrımı", allowedLanguages: allowed))
        XCTAssertTrue(ScriptCheck.isPlausible("Şu ığdır çöğüşü İstanbul'da.", allowedLanguages: allowed))
        XCTAssertTrue(ScriptCheck.isPlausible("2026, 15%, €40 — ok?", allowedLanguages: allowed),
                      "digits, punctuation and symbols carry no script and must never drop a segment")
    }

    /// The Welsh line is written in the Latin alphabet, so no script check can catch it.
    /// It is the case that proves the script check is not enough on its own: restricted
    /// detection has to stop it, by never letting cy be a candidate.
    func testWelshLinePassesTheScriptCheckAndNeedsRestrictedDetectionInstead() {
        XCTAssertTrue(ScriptCheck.isPlausible("Hwnnw'n 6, sanki...", allowedLanguages: ["tr", "en"]))
        XCTAssertEqual(ScriptCheck.dominantScript(of: "Hwnnw'n 6, sanki..."), .latin)
        XCTAssertFalse(LanguageSelection.default.allowed.contains("cy"))
    }

    func testAllowedLanguagesDecideWhichScriptsSurvive() {
        XCTAssertTrue(ScriptCheck.isPlausible("ありがとうございました", allowedLanguages: ["tr", "ja"]))
        XCTAssertTrue(ScriptCheck.isPlausible("好嗎?OK", allowedLanguages: ["zh"]))
        XCTAssertTrue(ScriptCheck.isPlausible("Да, мы уже об этом поговорили.", allowedLanguages: ["ru"]))
        XCTAssertFalse(ScriptCheck.isPlausible("Да, мы уже об этом поговорили.", allowedLanguages: ["de"]))
        // No restriction asked for means nothing is rejected.
        XCTAssertTrue(ScriptCheck.isPlausible("ありがとうございました", allowedLanguages: []))
    }

    func testDominantScriptClassification() {
        XCTAssertEqual(ScriptCheck.dominantScript(of: "ありがとう"), .kana)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "好嗎"), .cjk)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "Да, мы"), .cyrillic)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "안녕하세요"), .hangul)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "شكرا"), .arabic)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "ευχαριστώ"), .greek)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "תודה"), .hebrew)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "ขอบคุณ"), .thai)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "धन्यवाद"), .devanagari)
        XCTAssertEqual(ScriptCheck.dominantScript(of: "Merhaba"), .latin)
        // Nothing alphabetic at all: no verdict, and therefore no rejection.
        XCTAssertNil(ScriptCheck.dominantScript(of: "2026 — 15% ?!"))
        XCTAssertNil(ScriptCheck.dominantScript(of: ""))
    }

    func testTheLanguagesThisAppIsForAreAllLatin() {
        for code in ["tr", "en", "de"] {
            XCTAssertEqual(ScriptCheck.scripts(forLanguage: code), [.latin], "\(code)")
        }
        XCTAssertEqual(ScriptCheck.scripts(forLanguage: "ja"), [.kana, .cjk])
        // An unlisted code is assumed Latin, which is true of most of Whisper's list.
        XCTAssertEqual(ScriptCheck.scripts(forLanguage: "cy"), [.latin])
    }
}
