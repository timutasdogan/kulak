import XCTest
@testable import KulakCore

/// Tests that load a real Whisper model and transcribe real audio.
///
/// These are slow and they need the models installed, so they skip cleanly when the
/// model directory is empty rather than failing and hiding genuine regressions.
/// Every case here exists because a specific bug got through once already.
final class IntegrationTests: XCTestCase {

    // MARK: - Fixtures

    struct Clip: Decodable {
        let name: String, lang: String, file: String, reference: String, duration: Double
    }
    struct Turn: Decodable {
        let start: Double, end: Double, lang: String, reference: String, clip: String
    }
    struct Meeting: Decodable {
        let file: String, duration: Double, turns: [Turn]
    }
    struct Manifest: Decodable {
        let clips: [Clip], meeting: Meeting
    }

    static var fixturesDirectory: URL {
        if let env = ProcessInfo.processInfo.environment["KULAK_FIXTURES"] {
            return URL(fileURLWithPath: env)
        }
        // Bundle.module resources land next to the test binary.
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

    /// One shared engine: loading a 1 GB model per test would make this unusable.
    static var sharedEngine: WhisperEngine? = {
        WhisperEngine.silenceLibraryLogging()
        let manager = ModelManager.shared
        guard let descriptor = manager.resolveTranscriber(preferred: ModelCatalog.largeV3Q5.id) else { return nil }
        return try? WhisperEngine(modelPath: manager.url(for: descriptor).path, useGPU: true)
    }()

    /// Release the model before the test process exits.
    ///
    /// ggml frees its Metal device from a static destructor, which asserts
    /// (`GGML_ASSERT([rsets->data count] == 0)`) if a whisper context still holds
    /// residency sets. Without this, every test passes and `swift test` still exits
    /// non-zero with signal 6, which is exactly the kind of "green but not really"
    /// result that makes a suite worthless.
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

    // MARK: - The bug that mattered most

    /// Regression guard for cross-call context bleed.
    ///
    /// whisper.cpp defaults to seeding the decoder with the previous call's transcript.
    /// With that on, four unrelated English clips came back as a verbatim copy of an
    /// earlier clip and one English clip was transcribed into German. In the live path
    /// this would let a single chunk poison the rest of a meeting. This test transcribes
    /// three clips in three different languages back to back on ONE engine and checks
    /// that none of them contains a distinctive phrase from the previous one.
    func testNoContextBleedBetweenConsecutiveCalls() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()

        let picks = ["fleurs_de_00", "fleurs_en_02", "fleurs_tr_03"]
        var transcripts: [String: String] = [:]

        for name in picks {
            guard let clip = manifest.clips.first(where: { $0.name == name }) else {
                throw XCTSkip("fixture \(name) missing")
            }
            let a = try audio(clip.file)
            let segments = try engine.transcribe(samples: a.samples, options: options)
            transcripts[name] = segments.map(\.text).joined(separator: " ")
        }

        // Take a rare word from each reference and make sure it did not leak forwards.
        for (i, name) in picks.enumerated() where i > 0 {
            let previous = picks[i - 1]
            guard let previousReference = manifest.clips.first(where: { $0.name == previous })?.reference else { continue }
            let distinctive = TextMetrics.words(previousReference)
                .filter { $0.count >= 7 }
                .sorted { $0.count > $1.count }
                .prefix(3)
            let current = TextMetrics.normalise(transcripts[name] ?? "")
            for word in distinctive {
                XCTAssertFalse(current.contains(word),
                               "'\(word)' bled from \(previous) into \(name); no_context is not set")
            }
        }

        // And each one should still be roughly right, not empty.
        for name in picks {
            XCTAssertFalse((transcripts[name] ?? "").isEmpty, "\(name) produced nothing")
        }
    }

    /// The same engine transcribing the same clip twice must give the same answer.
    /// If state leaks between calls, the second run drifts.
    func testTranscriptionIsRepeatable() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        guard let clip = manifest.clips.first(where: { $0.name == "fleurs_de_00" }) else {
            throw XCTSkip("fixture missing")
        }
        let a = try audio(clip.file)
        let first = try engine.transcribe(samples: a.samples, options: options).map(\.text).joined(separator: " ")
        let second = try engine.transcribe(samples: a.samples, options: options).map(\.text).joined(separator: " ")
        XCTAssertEqual(TextMetrics.normalise(first), TextMetrics.normalise(second))
    }

    // MARK: - Silence must stay silent

    func testSilenceProducesNothing() throws {
        let engine = try requireEngine()
        let a = try audio("audio/silence_20s.wav")
        let segments = try engine.transcribe(samples: a.samples, options: options)
        XCTAssertTrue(segments.isEmpty,
                      "silence produced: \(segments.map(\.text).joined(separator: " | "))")
    }

    func testRoomToneProducesNothing() throws {
        let engine = try requireEngine()
        let a = try audio("audio/roomtone_15s.wav")
        let segments = try engine.transcribe(samples: a.samples, options: options)
        XCTAssertTrue(segments.isEmpty,
                      "room tone produced: \(segments.map(\.text).joined(separator: " | "))")
    }

    // MARK: - Accuracy floors

    /// Per-language ceilings on error rate. These are floors measured on clean read
    /// speech, set with headroom so they catch regressions rather than flapping.
    func testAccuracyPerLanguage() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()

        // Character error rate is the primary gate. Word error rate is a poor cross
        // language comparison: Turkish is agglutinative, so one wrong suffix ruins a
        // whole word, and number formatting ("7000" vs "7.000") counts as an error
        // without being one.
        let cerCeiling: [String: Double] = ["tr": 0.08, "de": 0.05, "en": 0.10]
        let werCeiling: [String: Double] = ["tr": 0.22, "de": 0.10, "en": 0.18]

        var wer: [String: [TextMetrics.Score]] = [:]
        var cer: [String: [TextMetrics.Score]] = [:]
        var detectedCorrectly = 0
        var total = 0

        for clip in manifest.clips {
            let a = try audio(clip.file)
            let segments = try engine.transcribe(samples: a.samples, options: options)
            let hypothesis = segments.map(\.text).joined(separator: " ")
            wer[clip.lang, default: []].append(TextMetrics.wer(reference: clip.reference, hypothesis: hypothesis))
            cer[clip.lang, default: []].append(TextMetrics.cer(reference: clip.reference, hypothesis: hypothesis))
            total += 1
            if segments.first?.language == clip.lang { detectedCorrectly += 1 }
        }

        for (lang, ceiling) in cerCeiling {
            guard let scores = cer[lang], !scores.isEmpty else { continue }
            let rate = TextMetrics.aggregate(scores).rate
            XCTAssertLessThan(rate, ceiling,
                              "\(lang) character error rate \(( rate * 100).fixed(1))% exceeds \((ceiling * 100).fixed(1))%")
        }
        for (lang, ceiling) in werCeiling {
            guard let scores = wer[lang], !scores.isEmpty else { continue }
            let rate = TextMetrics.aggregate(scores).rate
            XCTAssertLessThan(rate, ceiling,
                              "\(lang) word error rate \((rate * 100).fixed(1))% exceeds \((ceiling * 100).fixed(1))%")
        }

        // Auto-detect across three languages should be near perfect on clean speech.
        let accuracy = Double(detectedCorrectly) / Double(max(1, total))
        XCTAssertGreaterThan(accuracy, 0.92,
                             "language detection \(detectedCorrectly)/\(total)")
    }

    // MARK: - The multilingual meeting

    /// A 150 second recording that switches Turkish, German and English every turn.
    /// This is the closest fixture to the actual use case.
    func testMultilingualMeetingKeepsOrderAndLanguages() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)

        // This must exercise the SAME path the app uses on "auto". A plain
        // whisper_full call commits to one language for the whole file and drops most
        // of a trilingual meeting, which is exactly the bug this test exists to catch.
        let segments = try engine.transcribeMixedLanguage(samples: a.samples,
                                                          options: options,
                                                          vadModelPath: ModelManager.shared.vadPath())
        XCTAssertFalse(segments.isEmpty)

        // Timestamps must be non-decreasing and inside the recording.
        var previousStart = -1.0
        for segment in segments {
            XCTAssertGreaterThanOrEqual(segment.start, previousStart - 0.05,
                                        "timestamps went backwards at '\(segment.text)'")
            previousStart = segment.start
            XCTAssertLessThanOrEqual(segment.end, manifest.meeting.duration + 2.0,
                                     "segment ends past the end of the audio")
        }

        // Coverage. The baseline is the turn windows from the manifest, but those are
        // whole clip durations including each clip's own leading and trailing silence,
        // so roughly three quarters of that span is actual speech. The bar is set
        // against that reality rather than against a number the audio never contained.
        let turnWindowSeconds = manifest.meeting.turns.reduce(0.0) { $0 + ($1.end - $1.start) }
        let transcribedSeconds = segments.reduce(0.0) { $0 + $1.duration }
        XCTAssertGreaterThan(transcribedSeconds, turnWindowSeconds * 0.65,
                             "only \(transcribedSeconds.fixed(0))s transcribed across \(turnWindowSeconds.fixed(0))s of turn windows")

        // Every turn's reference should be findable near its true position. Check the
        // strongest content word of each turn lands within a few seconds of where it
        // actually was, which is what makes the SRT usable.
        var located = 0
        for turn in manifest.meeting.turns {
            let candidates = TextMetrics.words(turn.reference)
                .filter { $0.count >= 8 }
                .sorted { $0.count > $1.count }
            guard let needle = candidates.first else { continue }
            let hit = segments.first {
                TextMetrics.normalise($0.text).contains(needle)
                    && $0.start > turn.start - 6 && $0.start < turn.end + 6
            }
            if hit != nil { located += 1 }
        }
        let share = Double(located) / Double(max(1, manifest.meeting.turns.count))
        XCTAssertGreaterThan(share, 0.75,
                             "only \(located)/\(manifest.meeting.turns.count) turns landed near their true timestamp")
    }

    /// The whole reason the mixed-language path exists. If a single pass ever matches
    /// it, the extra machinery is not earning its keep and should be reconsidered.
    func testMixedLanguagePassBeatsSinglePassOnATrilingualRecording() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)

        let single = try engine.transcribe(samples: a.samples, options: options)
        let mixed = try engine.transcribeMixedLanguage(samples: a.samples,
                                                       options: options,
                                                       vadModelPath: ModelManager.shared.vadPath())

        let singleSeconds = single.reduce(0.0) { $0 + $1.duration }
        let mixedSeconds = mixed.reduce(0.0) { $0 + $1.duration }
        let singleLanguages = Set(single.compactMap(\.language))
        let mixedLanguages = Set(mixed.compactMap(\.language))

        XCTAssertGreaterThan(mixedSeconds, singleSeconds,
                             "mixed \(mixedSeconds.fixed(0))s vs single \(singleSeconds.fixed(0))s")
        XCTAssertGreaterThan(mixedLanguages.count, singleLanguages.count,
                             "mixed found \(mixedLanguages.sorted()), single found \(singleLanguages.sorted())")
        XCTAssertGreaterThanOrEqual(mixedLanguages.count, 3,
                                    "a Turkish/German/English recording should surface all three, got \(mixedLanguages.sorted())")
    }

    /// Auto-detect must not collapse a trilingual recording onto one language.
    func testMultilingualMeetingDetectsMoreThanOneLanguageWhenChunked() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        let a = try audio(manifest.meeting.file)

        // whisper_full commits to a single language per call, so a mixed meeting has to
        // be chunked for detection to follow the conversation. This mirrors what the
        // live path does.
        var detected = Set<String>()
        for turn in manifest.meeting.turns {
            let from = Int(turn.start * a.sampleRate)
            let to = min(a.samples.count, Int(turn.end * a.sampleRate))
            guard to > from else { continue }
            let slice = Array(a.samples[from..<to])
            if let language = try? engine.detectLanguage(samples: slice) {
                detected.insert(language.code)
            }
        }
        XCTAssertGreaterThanOrEqual(detected.count, 2,
                                    "a trilingual recording detected only \(detected)")
        XCTAssertTrue(detected.contains("tr"), "Turkish was not detected anywhere: \(detected)")
    }

    // MARK: - Language pinning

    func testPinnedLanguageIsRespected() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        guard let clip = manifest.clips.first(where: { $0.name == "fleurs_tr_00" }) else {
            throw XCTSkip("fixture missing")
        }
        var pinned = options
        pinned.language = "tr"
        let a = try audio(clip.file)
        let segments = try engine.transcribe(samples: a.samples, options: pinned)
        XCTAssertEqual(segments.first?.language, "tr")
        let score = TextMetrics.cer(reference: clip.reference,
                                    hypothesis: segments.map(\.text).joined(separator: " "))
        XCTAssertLessThan(score.rate, 0.10)
    }

    // MARK: - Diarization

    /// Two genuinely different voices, concatenated. The diarizer should call them two
    /// people rather than one. This is a low bar on purpose: MFCC clustering is the
    /// weakest component and the test should reflect what it can actually promise.
    func testDiarizerSeparatesTwoDistinctVoices() throws {
        let manifest = try requireManifest()
        // FLEURS records different speakers per clip, so two clips are two voices.
        guard let a = manifest.clips.first(where: { $0.name == "fleurs_tr_00" }),
              let b = manifest.clips.first(where: { $0.name == "fleurs_tr_05" }) else {
            throw XCTSkip("fixtures missing")
        }
        let first = try audio(a.file).samples
        let second = try audio(b.file).samples
        let combined = first + second
        let boundary = Double(first.count) / 16_000

        let segments = [
            TranscriptSegment(start: 0, end: boundary - 0.1, text: a.reference),
            TranscriptSegment(start: boundary, end: Double(combined.count) / 16_000, text: b.reference),
        ]
        let labelled = SpeakerDiarizer.assignSpeakers(to: segments, audio: combined, sampleRate: 16_000)
        XCTAssertEqual(Set(labelled.map(\.speaker)).count, 2,
                       "two different speakers were merged into \(Set(labelled.map(\.speaker)))")
    }

    /// One voice split into two segments must NOT become two speakers.
    func testDiarizerDoesNotSplitOneVoice() throws {
        let manifest = try requireManifest()
        guard let clip = manifest.clips.first(where: { $0.name == "fleurs_de_11" }) else {
            throw XCTSkip("fixture missing")
        }
        let samples = try audio(clip.file).samples
        let total = Double(samples.count) / 16_000
        guard total > 8 else { throw XCTSkip("clip too short to halve meaningfully") }

        let segments = [
            TranscriptSegment(start: 0, end: total / 2 - 0.1, text: "first half"),
            TranscriptSegment(start: total / 2, end: total, text: "second half"),
        ]
        let labelled = SpeakerDiarizer.assignSpeakers(to: segments, audio: samples, sampleRate: 16_000)
        XCTAssertEqual(Set(labelled.map(\.speaker)).count, 1,
                       "one voice was split into \(Set(labelled.map(\.speaker)))")
    }

    // MARK: - Export end to end

    func testFullExportPipelineWritesEveryFormat() throws {
        let engine = try requireEngine()
        let manifest = try requireManifest()
        guard let clip = manifest.clips.first(where: { $0.name == "fleurs_tr_00" }) else {
            throw XCTSkip("fixture missing")
        }
        let a = try audio(clip.file)
        var segments = try engine.transcribe(samples: a.samples, options: options)
        segments = segments.map { var s = $0; s.speaker = "Speaker 1"; s.channel = .remote; return s }

        var transcript = Transcript(title: "Test Toplantısı", segments: segments, model: engine.modelName)
        transcript.participants = ["Speaker 1"]

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kulak-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let written = try TranscriptExporter.writeAll(transcript, to: directory,
                                                      basename: TranscriptExporter.basename(for: transcript))
        XCTAssertEqual(written.count, TranscriptFormat.allCases.count)
        for url in written {
            let contents = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(contents.isEmpty, "\(url.lastPathComponent) is empty")
            // Turkish characters must survive the round trip to disk.
            if url.pathExtension == "md" || url.pathExtension == "txt" {
                XCTAssertTrue(contents.contains("Toplantısı"), "Turkish characters mangled in \(url.lastPathComponent)")
            }
        }
    }
}
