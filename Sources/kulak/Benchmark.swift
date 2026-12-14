import Foundation
import KulakCore

/// Measures word error rate over the FLEURS fixture corpus, per language and per model.
///
/// FLEURS is read speech recorded in good conditions, so these numbers are a floor.
/// A real video call brings compression, crosstalk and room noise, and will score worse.
/// The point of the benchmark is comparing models and catching regressions, not
/// predicting call quality.

struct FixtureClip: Decodable {
    let name: String
    let lang: String
    let file: String
    let reference: String
    let duration: Double
}

struct FixtureManifest: Decodable {
    let clips: [FixtureClip]
}

struct ClipResult: Codable {
    let name: String
    let lang: String
    let detectedLang: String?
    let reference: String
    let hypothesis: String
    let wer: Double
    let cer: Double
    let seconds: Double
    let audioSeconds: Double
}

func fixturesDirectory() -> URL {
    if let env = ProcessInfo.processInfo.environment["KULAK_FIXTURES"] {
        return URL(fileURLWithPath: env)
    }
    // Walk up from the executable to the package root, which is where Tests lives.
    var dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<6 {
        let candidate = dir.appendingPathComponent("Tests/KulakCoreTests/Fixtures")
        if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("manifest.json").path) {
            return candidate
        }
        dir = dir.deletingLastPathComponent()
    }
    return URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Developer/Kulak/Tests/KulakCoreTests/Fixtures")
}

func runBenchmark(models: ModelManager, modelIDs: [String], limit: Int, useGPU: Bool, jsonOut: String?,
                  allowedLanguages: Set<String>? = nil,
                  vadOverride: Bool? = nil, vadThreshold: Float? = nil, vadPad: Int? = nil) throws {
    WhisperEngine.silenceLibraryLogging()
    let fixtures = fixturesDirectory()
    let manifestURL = fixtures.appendingPathComponent("manifest.json")
    guard let data = try? Data(contentsOf: manifestURL) else {
        FileHandle.standardError.write(Data("no fixture manifest at \(manifestURL.path)\nRun: python3 Scripts/build_fixtures.py\n".utf8))
        exit(1)
    }
    let manifest = try JSONDecoder().decode(FixtureManifest.self, from: data)

    var report: [String: [ClipResult]] = [:]

    for modelID in modelIDs {
        guard let descriptor = ModelCatalog.byID(modelID), models.isInstalled(descriptor) else {
            FileHandle.standardError.write(Data("skipping \(modelID): not installed\n".utf8))
            continue
        }
        let engine = try WhisperEngine(modelPath: models.url(for: descriptor).path, useGPU: useGPU)

        print("")
        print("=== \(descriptor.displayName)  [\(modelID)]  gpu=\(useGPU) ===")
        print("clip".padded(to: 16) + " " + "lang".padded(to: 5) + " " + "det".padded(to: 5)
              + " " + "WER".paddedLeft(to: 7) + " " + "CER".paddedLeft(to: 7)
              + " " + "xRT".paddedLeft(to: 8) + "  first words")
        print(String(repeating: "-", count: 110))

        var results: [ClipResult] = []
        var byLang: [String: [TextMetrics.Score]] = [:]
        var cerByLang: [String: [TextMetrics.Score]] = [:]
        var languageHits = 0, languageTotal = 0

        let clips = limit > 0 ? Array(manifest.clips.prefix(limit)) : manifest.clips
        for clip in clips {
            let url = fixtures.appendingPathComponent(clip.file)
            guard let audio = try? WAV.read(url) else { continue }

            var options = WhisperEngine.Options.archival
            options.language = nil              // auto-detect, so language routing is under test too
            options.allowedLanguages = allowedLanguages   // nil unless --lang narrowed it
            options.vadModelPath = models.vadPath()
            options.useVAD = vadOverride ?? (models.vadPath() != nil)
            if let t = vadThreshold { options.vadThreshold = t }
            if let p = vadPad { options.vadSpeechPadMs = p }

            let started = Date()
            let segments = (try? engine.transcribe(samples: audio.samples, options: options)) ?? []
            let elapsed = Date().timeIntervalSince(started)

            let hypothesis = segments.map(\.text).joined(separator: " ")
            let detected = segments.first?.language
            let wer = TextMetrics.wer(reference: clip.reference, hypothesis: hypothesis)
            let cer = TextMetrics.cer(reference: clip.reference, hypothesis: hypothesis)

            byLang[clip.lang, default: []].append(wer)
            cerByLang[clip.lang, default: []].append(cer)
            languageTotal += 1
            if detected == clip.lang { languageHits += 1 }

            results.append(ClipResult(name: clip.name, lang: clip.lang, detectedLang: detected,
                                      reference: clip.reference, hypothesis: hypothesis,
                                      wer: wer.rate, cer: cer.rate,
                                      seconds: elapsed, audioSeconds: audio.duration))

            let preview = String(hypothesis.prefix(40)).replacingOccurrences(of: "\n", with: " ")
            let xrt = elapsed > 0 ? audio.duration / elapsed : 0
            print(clip.name.padded(to: 16) + " " + clip.lang.padded(to: 5)
                  + " " + (detected ?? "-").padded(to: 5)
                  + " " + ((wer.rate * 100).fixed(1) + "%").paddedLeft(to: 7)
                  + " " + ((cer.rate * 100).fixed(1) + "%").paddedLeft(to: 7)
                  + " " + (xrt.fixed(1) + "x").paddedLeft(to: 8)
                  + "  " + preview)
        }

        print(String(repeating: "-", count: 110))
        for lang in ["tr", "de", "en"] {
            guard let scores = byLang[lang], !scores.isEmpty else { continue }
            let w = TextMetrics.aggregate(scores)
            let c = TextMetrics.aggregate(cerByLang[lang] ?? [])
            print(lang.padded(to: 5) + "  n=" + String(scores.count).padded(to: 3)
                  + "  WER " + ((w.rate * 100).fixed(1) + "%").paddedLeft(to: 6)
                  + "   CER " + ((c.rate * 100).fixed(1) + "%").paddedLeft(to: 6))
        }
        let allW = TextMetrics.aggregate(byLang.values.flatMap { $0 })
        let allC = TextMetrics.aggregate(cerByLang.values.flatMap { $0 })
        let totalAudio = results.reduce(0) { $0 + $1.audioSeconds }
        let totalTime = results.reduce(0) { $0 + $1.seconds }
        print("TOTAL  n=" + String(results.count).padded(to: 3)
              + "  WER " + ((allW.rate * 100).fixed(1) + "%").paddedLeft(to: 6)
              + "   CER " + ((allC.rate * 100).fixed(1) + "%").paddedLeft(to: 6)
              + "   language detect \(languageHits)/\(languageTotal)"
              + "   " + (totalTime > 0 ? (totalAudio / totalTime).fixed(1) : "0") + "x realtime")
        report[modelID] = results
    }

    if let jsonOut {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(report).write(to: URL(fileURLWithPath: jsonOut))
        print("\nwrote \(jsonOut)")
    }
    print("""

    Caveat: FLEURS is read speech in clean conditions (CC-BY-4.0). Treat these numbers as
    a floor for model comparison, not as the error rate you will see on a live call.
    """)
}
