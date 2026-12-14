import XCTest
import AVFoundation
@testable import KulakCore

/// Tests that need no audio hardware and no model. Fast, deterministic, run everywhere.
final class UnitTests: XCTestCase {

    // MARK: - Ring buffer

    func testRingBufferRoundTrip() {
        let ring = FloatRingBuffer(capacity: 1000)
        let input: [Float] = (0..<500).map { Float($0) }
        input.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: $0.count) }
        XCTAssertEqual(ring.count, 500)
        let out = ring.read(max: 500)
        XCTAssertEqual(out, input)
        XCTAssertEqual(ring.count, 0)
        XCTAssertEqual(ring.overflowCount, 0)
    }

    func testRingBufferWrapsAround() {
        let ring = FloatRingBuffer(capacity: 100)
        // Fill, drain half, fill again: forces the write cursor past the end.
        var a = [Float](repeating: 1, count: 80)
        a.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: 80) }
        _ = ring.read(max: 60)
        a = [Float](repeating: 2, count: 70)
        a.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: 70) }
        let out = ring.read(max: 200)
        XCTAssertEqual(out.count, 90)
        XCTAssertEqual(Array(out.prefix(20)), [Float](repeating: 1, count: 20))
        XCTAssertEqual(Array(out.suffix(70)), [Float](repeating: 2, count: 70))
        XCTAssertEqual(ring.overflowCount, 0)
    }

    func testRingBufferDropsOldestOnOverflow() {
        let ring = FloatRingBuffer(capacity: 100)
        let a = [Float](repeating: 1, count: 100)
        a.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: 100) }
        let b = [Float](repeating: 2, count: 40)
        b.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: 40) }
        XCTAssertEqual(ring.overflowCount, 40, "the oldest 40 frames should have been dropped")
        let out = ring.read(max: 200)
        XCTAssertEqual(out.count, 100)
        XCTAssertEqual(Array(out.suffix(40)), b, "the newest audio must survive, not the stalest")
    }

    func testRingBufferHandlesWriteLargerThanCapacity() {
        let ring = FloatRingBuffer(capacity: 50)
        let big: [Float] = (0..<200).map { Float($0) }
        big.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: 200) }
        let out = ring.read(max: 100)
        XCTAssertEqual(out.count, 50)
        XCTAssertEqual(out.last, 199, "keeps the tail of an oversized write")
    }

    // MARK: - WAV

    func testWAVRoundTrip() throws {
        let samples: [Float] = (0..<16_000).map { sin(Float($0) * 0.05) * 0.5 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kulak-rt-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try WAV.write(samples: samples, sampleRate: 16_000, to: url)

        let read = try WAV.read(url)
        XCTAssertEqual(read.sampleRate, 16_000)
        XCTAssertEqual(read.samples.count, samples.count)
        XCTAssertEqual(read.duration, 1.0, accuracy: 0.001)
        // 16-bit quantisation error is bounded by 1/32768.
        for (a, b) in zip(samples, read.samples) {
            XCTAssertEqual(a, b, accuracy: 0.0001)
        }
    }

    func testWAVClampsWithoutWrapping() throws {
        // A sample above 1.0 must clip to full scale, not wrap to a negative value.
        let samples: [Float] = [2.0, -2.0, 1.0, -1.0, 0]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kulak-clip-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try WAV.write(samples: samples, sampleRate: 16_000, to: url)
        let read = try WAV.read(url)
        XCTAssertGreaterThan(read.samples[0], 0.9)
        XCTAssertLessThan(read.samples[1], -0.9)
    }

    func testStreamingWriterProducesReadableFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kulak-stream-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try StreamingWAVWriter(url: url, sampleRate: 16_000)
        for _ in 0..<10 {
            try writer.append([Float](repeating: 0.25, count: 1_600))
        }
        XCTAssertEqual(writer.duration, 1.0, accuracy: 0.001)
        try writer.close()

        let read = try WAV.read(url)
        XCTAssertEqual(read.samples.count, 16_000)
        XCTAssertEqual(read.samples[0], 0.25, accuracy: 0.001)
    }

    func testInterruptedStreamingFileIsStillReadable() throws {
        // Simulates a crash: write past the 30s flush point, never call close().
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kulak-crash-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let writer = try StreamingWAVWriter(url: url, sampleRate: 16_000)
            for _ in 0..<35 { try writer.append([Float](repeating: 0.1, count: 16_000)) }
            // deliberately no close(); let it fall out of scope
            _ = writer
        }
        let read = try WAV.read(url)
        XCTAssertGreaterThan(read.duration, 29, "periodic header patching should preserve most of the audio")
    }

    func testResamplePreservesDuration() throws {
        let samples = [Float](repeating: 0.3, count: 48_000)
        let out = try WAV.resample(samples, from: 48_000, to: 16_000)
        XCTAssertEqual(out.count, 16_000)
    }

    // MARK: - Text metrics

    func testWERIdentical() {
        let s = TextMetrics.wer(reference: "hello world", hypothesis: "hello world")
        XCTAssertEqual(s.rate, 0)
        XCTAssertEqual(s.errors, 0)
    }

    func testWERCountsEditTypes() {
        // reference: the cat sat on the mat
        // hypothesis: the cat sat on mat      (one deletion)
        let s = TextMetrics.wer(reference: "the cat sat on the mat", hypothesis: "the cat sat on mat")
        XCTAssertEqual(s.referenceLength, 6)
        XCTAssertEqual(s.errors, 1)
        XCTAssertEqual(s.rate, 1.0 / 6.0, accuracy: 0.0001)
    }

    func testWERIgnoresPunctuationAndCase() {
        let s = TextMetrics.wer(reference: "Teknoloji, çözümü sanal bir tur sunarak getirir.",
                                hypothesis: "teknoloji çözümü sanal bir tur sunarak getirir")
        XCTAssertEqual(s.rate, 0, "punctuation and case must not count as errors")
    }

    func testWERKeepsTurkishDiacritics() {
        // Losing "ö"/"ğ" IS an error; normalisation must not paper over it.
        let s = TextMetrics.wer(reference: "öğrenciler müzedeki", hypothesis: "ogrenciler muzedeki")
        XCTAssertEqual(s.errors, 2)
    }

    func testCERIsGentlerThanWERForSuffixErrors() {
        // Turkish is agglutinative: one wrong suffix ruins a word but few characters.
        let wer = TextMetrics.wer(reference: "bir akvaryumu ziyaret", hypothesis: "bir akvaryum ziyaret")
        let cer = TextMetrics.cer(reference: "bir akvaryumu ziyaret", hypothesis: "bir akvaryum ziyaret")
        XCTAssertGreaterThan(wer.rate, cer.rate)
    }

    func testAggregateWeightsByReferenceLength() {
        // A 1-word clip with 1 error and a 99-word clip with 0 must not average to 50%.
        let short = TextMetrics.wer(reference: "yes", hypothesis: "no")
        let long = TextMetrics.wer(reference: Array(repeating: "word", count: 99).joined(separator: " "),
                                   hypothesis: Array(repeating: "word", count: 99).joined(separator: " "))
        let total = TextMetrics.aggregate([short, long])
        XCTAssertEqual(total.rate, 1.0 / 100.0, accuracy: 0.0001)
    }

    func testWERHandlesEmptyHypothesis() {
        let s = TextMetrics.wer(reference: "a b c", hypothesis: "")
        XCTAssertEqual(s.rate, 1.0)
        XCTAssertEqual(s.deletions, 3)
    }

    // MARK: - Hallucination filter

    func testFiltersTurkishSubtitleBoilerplate() {
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Altyazı M.K."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("altyazi m.k"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Abone olmayı unutmayın"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Bizi izlediğiniz için teşekkür ederiz"))
    }

    func testFiltersGermanAndEnglishBoilerplate() {
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Untertitel der Amara.org-Community"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Untertitelung des ZDF für funk, 2017"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Thanks for watching!"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("[Music]"))
    }

    func testKeepsRealMeetingSpeech() {
        let real = [
            "Teknoloji çözümü sanal bir tur sunarak getirir.",
            "Ich glaube, wir sollten das nächste Woche besprechen.",
            "Can you share your screen again please?",
            "Evet, katılıyorum.",
            "Ja.",
            "Okay.",
        ]
        for line in real {
            XCTAssertFalse(HallucinationFilter.isLikelyHallucination(line), "wrongly filtered: \(line)")
        }
    }

    func testCatchesRepetitionLoops() {
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("yeah yeah yeah yeah yeah yeah yeah yeah"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("la la la la la la la la la la"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("ve ve ve ve ve ve ve ve ve ve ve ve"))
    }

    func testDoesNotFlagLegitimateRepetition() {
        XCTAssertFalse(HallucinationFilter.isLikelyHallucination("no no, that is not what I meant"))
        XCTAssertFalse(HallucinationFilter.isLikelyHallucination("çok çok iyi"))
    }

    func testCatchesImplausibleSpeakingRate() {
        let fast = String(repeating: "kelime ", count: 40)   // ~280 chars
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination(fast, duration: 2.0))
        XCTAssertFalse(HallucinationFilter.isLikelyHallucination("kısa bir cümle", duration: 2.0))
    }

    // MARK: - Streaming chunker

    func testChunkerEmitsOnSilence() {
        let chunker = StreamingChunker(options: .init(minSeconds: 1, maxSeconds: 10,
                                                      silenceSeconds: 0.4, overlapSeconds: 0))
        var emitted: [StreamingChunker.Chunk] = []
        // 2s of tone, then 1s of silence.
        emitted += chunker.push(tone(seconds: 2))
        emitted += chunker.push([Float](repeating: 0, count: 16_000))
        XCTAssertFalse(emitted.isEmpty, "a clear pause after speech should produce a chunk")
        XCTAssertTrue(emitted[0].containedSpeech)
        XCTAssertGreaterThan(emitted[0].duration, 1.5)
    }

    func testChunkerForcesCutAtMaxLength() {
        let chunker = StreamingChunker(options: .init(minSeconds: 1, maxSeconds: 3,
                                                      silenceSeconds: 5, overlapSeconds: 0))
        let emitted = chunker.push(tone(seconds: 10))
        XCTAssertGreaterThanOrEqual(emitted.count, 3, "continuous speech must still be cut at maxSeconds")
        for c in emitted { XCTAssertLessThanOrEqual(c.duration, 3.5) }
    }

    func testChunkerDropsPureSilence() {
        let chunker = StreamingChunker(options: .init(minSeconds: 1, maxSeconds: 2, silenceSeconds: 0.3))
        let emitted = chunker.push([Float](repeating: 0, count: 16_000 * 10))
        XCTAssertTrue(emitted.isEmpty, "silence should never be sent to the decoder")
    }

    func testChunkerTimestampsAdvanceMonotonically() {
        let chunker = StreamingChunker(options: .init(minSeconds: 1, maxSeconds: 2,
                                                      silenceSeconds: 5, overlapSeconds: 0))
        let emitted = chunker.push(tone(seconds: 9))
        var last = -1.0
        for c in emitted {
            XCTAssertGreaterThan(c.startTime, last)
            last = c.startTime
        }
        // Cumulative start times must track real elapsed audio, not drift.
        // Whatever has not been cut yet is still legitimately buffered, so account
        // for it rather than expecting the last chunk to reach the end.
        if let final = emitted.last {
            XCTAssertEqual(final.startTime + final.duration + chunker.bufferedSeconds,
                           9.0, accuracy: 0.6)
        }
    }

    func testChunkerFlushReturnsTail() {
        let chunker = StreamingChunker(options: .init(minSeconds: 30, maxSeconds: 60, silenceSeconds: 30))
        _ = chunker.push(tone(seconds: 2))
        let tail = chunker.flush()
        XCTAssertNotNil(tail, "the end of a meeting must not be swallowed")
        XCTAssertEqual(tail!.duration, 2.0, accuracy: 0.2)
    }

    // MARK: - Transcript model

    func testCoalesceMergesSameSpeaker() {
        let segs = [
            TranscriptSegment(start: 0, end: 2, text: "Merhaba", speaker: "Me", language: "tr"),
            TranscriptSegment(start: 2.3, end: 4, text: "nasılsın", speaker: "Me", language: "tr"),
            TranscriptSegment(start: 5, end: 7, text: "iyiyim", speaker: "Speaker 1", language: "tr"),
        ]
        let t = Transcript(title: "t", segments: segs)
        let merged = t.coalesced()
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].text, "Merhaba nasılsın")
        XCTAssertEqual(merged[0].end, 4)
    }

    func testCoalesceRespectsGapAndSpeaker() {
        let segs = [
            TranscriptSegment(start: 0, end: 2, text: "a", speaker: "Me"),
            TranscriptSegment(start: 20, end: 22, text: "b", speaker: "Me"),
        ]
        let merged = Transcript(title: "t", segments: segs).coalesced(maxGap: 1.2)
        XCTAssertEqual(merged.count, 2, "an 18 second gap is not the same utterance")
    }

    func testCoalesceDoesNotMergeAcrossLanguages() {
        let segs = [
            TranscriptSegment(start: 0, end: 2, text: "Merhaba", speaker: "Me", language: "tr"),
            TranscriptSegment(start: 2.2, end: 4, text: "hello", speaker: "Me", language: "en"),
        ]
        XCTAssertEqual(Transcript(title: "t", segments: segs).coalesced().count, 2)
    }

    func testTalkTimeShares() {
        let segs = [
            TranscriptSegment(start: 0, end: 30, text: "x", speaker: "Me"),
            TranscriptSegment(start: 30, end: 40, text: "y", speaker: "Speaker 1"),
        ]
        let talk = Transcript(title: "t", segments: segs).talkTimeBySpeaker
        XCTAssertEqual(talk.first?.speaker, "Me")
        XCTAssertEqual(talk.first?.share ?? 0, 0.75, accuracy: 0.001)
    }

    // MARK: - Exporters

    func testSRTTimestampFormat() {
        XCTAssertEqual(TranscriptExporter.srtTimestamp(0), "00:00:00,000")
        XCTAssertEqual(TranscriptExporter.srtTimestamp(3661.5), "01:01:01,500")
        XCTAssertEqual(TranscriptExporter.vttTimestamp(3661.5), "01:01:01.500")
        XCTAssertEqual(TranscriptExporter.humanTimestamp(65), "1:05")
        XCTAssertEqual(TranscriptExporter.humanTimestamp(3725), "1:02:05")
    }

    func testSRTIsWellFormed() {
        let t = Transcript(title: "Test", segments: [
            TranscriptSegment(start: 0, end: 2.5, text: "Merhaba", speaker: "Me"),
            TranscriptSegment(start: 3, end: 5, text: "Hallo", speaker: "Speaker 1"),
        ])
        let srt = TranscriptExporter.srt(t)
        let blocks = srt.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        XCTAssertEqual(blocks.count, 2)
        XCTAssertTrue(srt.contains("00:00:00,000 --> 00:00:02,500"))
        XCTAssertTrue(srt.contains("[Me] Merhaba"))
    }

    func testZeroLengthSegmentGetsNonZeroSubtitleDuration() {
        // A zero-duration cue is invalid in SRT and breaks most players.
        let t = Transcript(title: "T", segments: [
            TranscriptSegment(start: 5, end: 5, text: "hm", speaker: "Me"),
        ])
        XCTAssertTrue(TranscriptExporter.srt(t).contains("00:00:05,000 --> 00:00:05,100"))
    }

    func testJSONRoundTrips() throws {
        let original = Transcript(title: "Toplantı", segments: [
            TranscriptSegment(start: 0, end: 1, text: "Merhaba dünya", speaker: "Me", language: "tr", confidence: 0.9),
        ], model: "ggml-large-v3-q5_0.bin", languageMode: "auto")
        let json = try TranscriptExporter.json(original)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let back = try decoder.decode(Transcript.self, from: Data(json.utf8))
        XCTAssertEqual(back.title, "Toplantı")
        XCTAssertEqual(back.segments.first?.text, "Merhaba dünya")
        XCTAssertEqual(back.segments.first?.language, "tr")
    }

    func testMarkdownIncludesProvenanceAndWarnings() {
        let t = Transcript(title: "Weekly", segments: [
            TranscriptSegment(start: 0, end: 2, text: "clear speech", speaker: "Me", language: "en", confidence: 0.95),
            TranscriptSegment(start: 3, end: 5, text: "mumbled bit", speaker: "Speaker 1", language: "en", confidence: 0.2),
        ], model: "ggml-large-v3-q5_0.bin")
        let md = TranscriptExporter.markdown(t)
        XCTAssertTrue(md.contains("# Weekly"))
        XCTAssertTrue(md.contains("ggml-large-v3-q5_0.bin"))
        XCTAssertTrue(md.contains("⚠︎"), "low-confidence passages must be visibly flagged")
        XCTAssertTrue(md.lowercased().contains("verify"), "the export must tell the reader to verify it")
    }

    func testBasenameIsFilesystemSafe() {
        var t = Transcript(title: "Q3 / Planning: budget?")
        t.startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let name = TranscriptExporter.basename(for: t)
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(":"))
        XCTAssertFalse(name.contains("?"))
    }

    // MARK: - Meet detection

    func testMeetCodeExtraction() {
        XCTAssertEqual(MeetDetector.meetCode(from: "https://meet.google.com/abc-defg-hij"), "abc-defg-hij")
        XCTAssertEqual(MeetDetector.meetCode(from: "https://meet.google.com/abc-defg-hij?authuser=0"), "abc-defg-hij")
        XCTAssertNil(MeetDetector.meetCode(from: "https://meet.google.com/"))
        XCTAssertNil(MeetDetector.meetCode(from: "https://meet.google.com/landing"))
        XCTAssertNil(MeetDetector.meetCode(from: "https://zoom.us/j/123"))
        XCTAssertNil(MeetDetector.meetCode(from: "not a url"))
    }

    func testTabTitleCleaning() {
        XCTAssertEqual(MeetDetector.cleanTitle("Weekly sync - Google Chrome"), "Weekly sync")
        XCTAssertEqual(MeetDetector.cleanTitle("Meet - abc-defg-hij"), "abc-defg-hij")
        XCTAssertEqual(MeetDetector.cleanTitle("Google Meet"), "")
    }

    // MARK: - Diarization maths

    func testCosineDistanceBounds() {
        let a: [Float] = [1, 0, 0]
        let b: [Float] = [0, 1, 0]
        XCTAssertEqual(SpeakerDiarizer.cosineDistance(a, a), 0, accuracy: 0.0001)
        XCTAssertEqual(SpeakerDiarizer.cosineDistance(a, b), 1, accuracy: 0.0001)
    }

    func testClusteringSeparatesTwoTightGroups() {
        // Two obvious clusters far apart.
        let groupA: [[Float]] = (0..<4).map { i in normalise([1, 0.02 * Float(i), 0]) }
        let groupB: [[Float]] = (0..<4).map { i in normalise([0, 1, 0.02 * Float(i)]) }
        let labels = SpeakerDiarizer.agglomerativeCluster(groupA + groupB, threshold: 0.4, maxClusters: 6)
        XCTAssertEqual(Set(labels).count, 2)
        XCTAssertEqual(Set(labels[0..<4]).count, 1)
        XCTAssertEqual(Set(labels[4..<8]).count, 1)
    }

    func testClusteringKeepsOneGroupTogether() {
        let group: [[Float]] = (0..<6).map { i in normalise([1, 0.01 * Float(i), 0]) }
        let labels = SpeakerDiarizer.agglomerativeCluster(group, threshold: 0.4, maxClusters: 6)
        XCTAssertEqual(Set(labels).count, 1, "one voice must not be split into several speakers")
    }

    func testClusteringRespectsMaxSpeakers() {
        let points: [[Float]] = (0..<10).map { i in
            var v = [Float](repeating: 0, count: 10); v[i] = 1; return v
        }
        let labels = SpeakerDiarizer.agglomerativeCluster(points, threshold: 0.01, maxClusters: 3)
        XCTAssertLessThanOrEqual(Set(labels).count, 3)
    }

    func testMFCCEmbeddingIsStableForSameSignal() {
        let extractor = MFCCExtractor()
        let signal = tone(seconds: 2, frequency: 220)
        guard let a = extractor.embedding(for: signal),
              let b = extractor.embedding(for: signal) else {
            return XCTFail("embedding failed")
        }
        XCTAssertEqual(SpeakerDiarizer.cosineDistance(a, b), 0, accuracy: 0.0001)
    }

    func testMFCCEmbeddingDistinguishesDifferentTimbres() {
        let extractor = MFCCExtractor()
        // A pure low tone and a bright harmonic-rich tone should not look alike.
        let low = tone(seconds: 2, frequency: 150)
        let bright = (0..<32_000).map { i -> Float in
            let t = Float(i) / 16_000
            return 0.3 * (sin(2 * .pi * 900 * t) + 0.6 * sin(2 * .pi * 1800 * t) + 0.4 * sin(2 * .pi * 3200 * t))
        }
        guard let a = extractor.embedding(for: low), let b = extractor.embedding(for: bright) else {
            return XCTFail("embedding failed")
        }
        XCTAssertGreaterThan(SpeakerDiarizer.cosineDistance(a, b), 0.2)
    }

    // MARK: - Model catalog

    func testCatalogEntriesAreConsistent() {
        for m in ModelCatalog.all {
            XCTAssertFalse(m.id.isEmpty)
            XCTAssertFalse(m.fileName.isEmpty)
            XCTAssertGreaterThan(m.byteSize, 0)
            XCTAssertEqual(m.sha256.count, 64, "\(m.id) needs a full sha256")
            XCTAssertTrue(m.url.absoluteString.hasPrefix("https://"))
            XCTAssertNotNil(ModelCatalog.byID(m.id))
        }
    }

    func testRecommendedModelIsAKnownTranscriber() {
        XCTAssertTrue(ModelCatalog.transcribers.contains(ModelCatalog.recommended))
        XCTAssertFalse(ModelCatalog.recommended.isVAD)
    }

    // MARK: - Helpers

    private func tone(seconds: Double, frequency: Float = 440) -> [Float] {
        let n = Int(seconds * 16_000)
        return (0..<n).map { 0.4 * sin(2 * .pi * frequency * Float($0) / 16_000) }
    }

    private func normalise(_ v: [Float]) -> [Float] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return n > 0 ? v.map { $0 / n } : v
    }
}
