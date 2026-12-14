import XCTest
@testable import KulakCore

/// What the restricted language path does to real audio.
///
/// These load the large-v3 model, so they skip cleanly when no model is installed
/// rather than failing and hiding a genuine regression.
final class LanguageSelectionIntegrationTests: XCTestCase {

    // MARK: - Fixtures

    struct Turn: Decodable {
        let start: Double, end: Double, lang: String, reference: String, clip: String
    }
    struct Meeting: Decodable {
        let file: String, duration: Double, turns: [Turn]
    }
    struct Manifest: Decodable {
        let meeting: Meeting
    }

    static var fixturesDirectory: URL {
        if let env = ProcessInfo.processInfo.environment["KULAK_FIXTURES"] {
            return URL(fileURLWithPath: env)
        }
        if let resource = Bundle.module.url(forResource: "Fixtures/manifest", withExtension: "json") {
            return resource.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Developer/Kulak/Tests/KulakCoreTests/Fixtures")
    }

    static var manifest: Manifest? = {
        let url = fixturesDirectory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }()

    /// One engine for the whole class. IntegrationTests keeps its own and releases it in
    /// its class tearDown, so at most one 1 GB model is resident at a time.
    static var sharedEngine: WhisperEngine? = {
        WhisperEngine.silenceLibraryLogging()
        let manager = ModelManager.shared
        guard let descriptor = manager.resolveTranscriber(preferred: ModelCatalog.largeV3Q5.id) else { return nil }
        return try? WhisperEngine(modelPath: manager.url(for: descriptor).path, useGPU: true)
    }()

    /// ggml frees its Metal device from a static destructor and asserts if a whisper
    /// context still holds residency sets, which turns a green suite into signal 6.
    override class func tearDown() {
        sharedEngine = nil
        super.tearDown()
    }

    private func requireEngine() throws -> WhisperEngine {
        guard let engine = Self.sharedEngine else {
            throw XCTSkip("No Whisper model installed. Run: kulak models --install large-v3-q5_0")
        }
        return engine
    }

    private func requireManifest() throws -> Manifest {
        guard let m = Self.manifest else {
            throw XCTSkip("No fixture manifest. Run: python3 Scripts/build_fixtures.py")
        }
        return m
    }

    private func audio(_ relativePath: String) throws -> WAV.Audio {
        try WAV.read(Self.fixturesDirectory.appendingPathComponent(relativePath))
    }

    private var options: WhisperEngine.Options {
        var o = WhisperEngine.Options.archival
        o.language = nil
        o.vadModelPath = ModelManager.shared.vadPath()
        o.useVAD = ModelManager.shared.vadPath() != nil
        return o
    }

    // MARK: - The allowed set is a hard boundary

    /// The trilingual fixture contains real German. Told the meeting is Turkish and
    /// English, not one segment may come back labelled German — or Japanese, or Welsh.
    func testAllowedSetKeepsGermanOutOfATurkishEnglishMeeting() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)

        let segments = try engine.transcribeMixedLanguage(samples: a.samples,
                                                          options: options,
                                                          vadModelPath: ModelManager.shared.vadPath(),
                                                          allowed: ["tr", "en"])
        XCTAssertFalse(segments.isEmpty, "restricting the language set silenced the whole file")

        let languages = Set(segments.compactMap(\.language))
        XCTAssertTrue(languages.isSubset(of: ["tr", "en"]),
                      "segments came back in \(languages.sorted()), outside the allowed set")
        XCTAssertFalse(languages.contains("de"), "German survived a tr,en restriction")
    }

    /// The same audio with German allowed must still find all three, so the restriction
    /// is doing its job and not just suppressing everything that is not Turkish.
    func testAddingGermanToTheSetBringsGermanBack() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)

        let segments = try engine.transcribeMixedLanguage(samples: a.samples,
                                                          options: options,
                                                          vadModelPath: ModelManager.shared.vadPath(),
                                                          allowed: ["tr", "en", "de"])
        let languages = Set(segments.compactMap(\.language))
        XCTAssertTrue(languages.isSubset(of: ["tr", "en", "de"]),
                      "segments came back in \(languages.sorted()), outside the allowed set")
        XCTAssertEqual(languages, ["tr", "en", "de"],
                       "a Turkish/German/English recording should surface all three, got \(languages.sorted())")
    }

    /// One allowed language is a pin: no detection runs, and nothing else can appear.
    func testASingleAllowedLanguageIsPinned() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)

        let segments = try engine.transcribeMixedLanguage(samples: Array(a.samples.prefix(16_000 * 30)),
                                                          options: options,
                                                          vadModelPath: ModelManager.shared.vadPath(),
                                                          allowed: ["tr"])
        XCTAssertEqual(Set(segments.compactMap(\.language)).subtracting(["tr"]), [],
                       "a tr-only meeting produced \(Set(segments.compactMap(\.language)).sorted())")
    }

    // MARK: - Detection

    /// Noise is where the old detector invented Japanese at 0.99. Restricted, the worst
    /// it can do is pick the wrong one of two plausible answers.
    func testNoiseCanOnlyDetectAnAllowedLanguage() throws {
        let engine = try requireEngine()
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<32_000).map { _ in Float.random(in: -0.2...0.2, using: &generator) }

        let detected = try engine.detectLanguage(samples: noise, allowed: ["tr", "en"])
        XCTAssertTrue(["tr", "en"].contains(detected.code),
                      "white noise detected as \(detected.code), outside the allowed set")
        XCTAssertGreaterThanOrEqual(detected.confidence, 0)
        XCTAssertLessThanOrEqual(detected.confidence, 1)
    }

    /// Confidence is renormalised inside the set, so two languages that split the
    /// probability evenly report about 0.5 rather than two small unrelated numbers.
    func testRestrictedConfidenceIsRenormalisedInsideTheSet() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)
        let clip = Array(a.samples.prefix(16_000 * 20))

        let unrestricted = try engine.detectLanguage(samples: clip)
        let restricted = try engine.detectLanguage(samples: clip, allowed: ["tr", "en"])
        XCTAssertTrue(["tr", "en"].contains(restricted.code))
        if unrestricted.code == restricted.code {
            XCTAssertGreaterThanOrEqual(restricted.confidence, unrestricted.confidence - 1e-6,
                                        "renormalising inside the set can only raise the winner's share")
        }
    }

    func testUnknownLanguageCodesAreRejectedByName() throws {
        let engine = try requireEngine()
        let clip = [Float](repeating: 0.01, count: 16_000)
        XCTAssertThrowsError(try engine.detectLanguage(samples: clip, allowed: ["tr", "klingon"])) { error in
            guard case WhisperEngine.EngineError.unknownLanguages(let codes) = error else {
                return XCTFail("expected unknownLanguages, got \(error)")
            }
            XCTAssertEqual(codes, ["klingon"])
            XCTAssertTrue(error.localizedDescription.contains("klingon"),
                          "the error must name the code the user typed: \(error.localizedDescription)")
        }
    }

    /// RecordingSession still carries the selection as a string. "tr,en" is not a code
    /// whisper_lang_id can resolve, so the engine has to read it as a set instead of
    /// handing it to the decoder.
    func testEngineAcceptsAStoredSelectionStringAsALanguage() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)

        var stringOptions = options
        stringOptions.language = "tr,en"
        let segments = try engine.transcribeMixedLanguage(samples: Array(a.samples.prefix(16_000 * 40)),
                                                          options: stringOptions,
                                                          vadModelPath: ModelManager.shared.vadPath())
        XCTAssertFalse(segments.isEmpty)
        XCTAssertTrue(Set(segments.compactMap(\.language)).isSubset(of: ["tr", "en"]))
    }
}
