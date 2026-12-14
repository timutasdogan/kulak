import Foundation
import KulakCore
import AVFoundation

// Kulak command line. This is both a genuinely useful headless tool and the
// harness the test suite and the benchmark drive.

setvbuf(stdout, nil, _IOLBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "help"
let rest = Array(arguments.dropFirst())

func flag(_ name: String) -> Bool { rest.contains("--\(name)") }
func option(_ name: String, default def: String? = nil) -> String? {
    guard let i = rest.firstIndex(of: "--\(name)"), i + 1 < rest.count else { return def }
    return rest[i + 1]
}
func positional(_ index: Int) -> String? {
    let values = rest.filter { !$0.hasPrefix("--") }
    // Drop values that are actually option arguments.
    var skip = Set<Int>()
    for (i, a) in rest.enumerated() where a.hasPrefix("--") {
        if i + 1 < rest.count && !rest[i + 1].hasPrefix("--") { skip.insert(i + 1) }
    }
    let cleaned = rest.enumerated().filter { !$0.element.hasPrefix("--") && !skip.contains($0.offset) }.map(\.element)
    _ = values
    return index < cleaned.count ? cleaned[index] : nil
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + message + "\n").utf8))
    exit(1)
}

let models = ModelManager.shared

func loadEngine() throws -> WhisperEngine {
    WhisperEngine.silenceLibraryLogging()
    guard let descriptor = models.resolveTranscriber(preferred: option("model")) else {
        fail("""
        no transcription model installed.
        Run:  kulak models --install large-v3-q5_0
        """)
    }
    if let want = option("model"), ModelCatalog.byID(want) == nil {
        fail("unknown model '\(want)'. Known: " + ModelCatalog.transcribers.map(\.id).joined(separator: ", "))
    }
    return try WhisperEngine(modelPath: models.url(for: descriptor).path,
                             useGPU: !flag("cpu"))
}

/// Read `--lang`. "auto" keeps the pre-v2 meaning on the command line — detect over all
/// 99 languages — because that is what someone measuring the detector expects. Anything
/// else is a set the meeting is restricted to: "tr", "tr,en", "tr,en,de".
/// Returns nil for "auto"; a typo exits here rather than three minutes into a decode.
func languageSelectionOption() -> LanguageSelection? {
    let raw = option("lang", default: "auto")!
    guard raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "auto" else { return nil }
    let selection = LanguageSelection(storageString: raw)
    if !selection.unknownCodes.isEmpty {
        fail("unknown language code \(selection.unknownCodes.joined(separator: ", ")) in --lang \(raw). Use ISO 639-1 codes, for example --lang tr,en")
    }
    return selection
}

func defaultOutputDirectory() -> URL {
    if let o = option("out") { return URL(fileURLWithPath: (o as NSString).expandingTildeInPath) }
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    return docs.appendingPathComponent("Kulak", isDirectory: true)
}

// MARK: - Commands

switch command {

case "doctor":
    print("Kulak doctor")
    print(String(repeating: "-", count: 52))
    print("macOS            \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("whisper backend  \(WhisperEngine.systemInfo.replacingOccurrences(of: "\n", with: " "))")
    print("model directory  \(models.directory.path)")
    print("")
    print("Models:")
    for m in ModelCatalog.all {
        let mark = models.isInstalled(m) ? "installed" : "missing  "
        print("  [" + mark + "] " + m.id.padded(to: 30) + " " + (m.gigabytes.fixed(2) + " GB").paddedLeft(to: 9) + "  " + m.displayName)
    }
    print("")
    let micStatus = MicrophoneRecorder.authorizationStatus
    let micText: String
    switch micStatus {
    case .authorized: micText = "granted"
    case .denied: micText = "DENIED - System Settings > Privacy & Security > Microphone"
    case .restricted: micText = "restricted by policy"
    case .notDetermined: micText = "not asked yet"
    @unknown default: micText = "unknown"
    }
    print("Microphone       \(micText)")
    switch AppleEventsPermission.status {
    case .granted: print("Automation       granted (meeting titles available)")
    case .denied: print("Automation       denied (meeting titles unavailable, detection still works)")
    case .notDetermined: print("Automation       not asked yet")
    case .unknown: print("Automation       unknown")
    }
    do {
        let out = try AudioDevices.defaultOutputDeviceID()
        print("Output device    \(try AudioDevices.name(of: out)) @ \(Int(try AudioDevices.nominalSampleRate(of: out))) Hz")
    } catch {
        print("Output device    ERROR \(error.localizedDescription)")
    }
    do {
        let playing = try AudioProcesses.currentlyPlaying()
        print("Playing audio    \(playing.isEmpty ? "nothing" : playing.map(\.displayName).joined(separator: ", "))")
    } catch {
        print("Playing audio    ERROR \(error.localizedDescription)")
    }
    print("")
    switch ProcessTapRecorder.systemAudioPermission() {
    case .granted: print("System audio    permitted")
    case .denied:  print("System audio    DENIED - Privacy & Security > Screen & System Audio Recording")
    case .undetermined(let why): print("System audio    could not determine (\(why))")
    }
    print("Meeting host    \(ProcessTapRecorder.meetingHostIsRunning() ? "a browser is running" : "no browser running")")
    print("")
    print("System audio capture test:")
    do {
        let tap = try ProcessTapRecorder.forActiveMeeting()
        try tap.start()
        Thread.sleep(forTimeInterval: 1.0)
        let frames = tap.framesDelivered
        try tap.stop()
        if let asbd = tap.tapStreamDescription {
            print("  tap format     \(Int(asbd.mSampleRate)) Hz, \(asbd.mChannelsPerFrame) ch")
        }
        print("  captured       \(frames) frames in 1s at 16 kHz \(frames > 8000 ? "OK" : "(low - is anything playing?)")")
    } catch {
        print("  FAILED         \(error.localizedDescription)")
    }

case "captest":
    // Capture system audio for N seconds and report exactly what arrived.
    // Used to prove the sample-rate maths end to end: if this says 10.0s for a
    // 10s capture, timestamps in real transcripts are trustworthy.
    let seconds = Double(option("seconds", default: "5")!) ?? 5
    let target = option("bundle")
    let recorder: ProcessTapRecorder
    if flag("global") {
        recorder = ProcessTapRecorder(configuration: .init(processObjectIDs: [],
                                                           label: "Kulak captest",
                                                           allowGlobalTap: true))
        print("tapping: EVERYTHING on this Mac (diagnostic only; captures other apps too)")
    } else if let target {
        let procs = try AudioProcesses.matching(bundleFragments: [target])
        guard !procs.isEmpty else { fail("no audio process matching '\(target)'") }
        print("tapping: " + procs.map { "\($0.bundleID ?? "?")(\($0.pid))" }.joined(separator: ", "))
        recorder = ProcessTapRecorder(configuration: .init(processObjectIDs: procs.map(\.objectID), label: "Kulak captest"))
    } else {
        recorder = try ProcessTapRecorder.forActiveMeeting(label: "Kulak captest")
        print("tapping: active meeting hosts")
    }

    var captured: [Float] = []
    let capturedLock = NSLock()
    recorder.onSamples = { s in capturedLock.lock(); captured.append(contentsOf: s); capturedLock.unlock() }

    let wallStart = Date()
    try recorder.start()
    if let asbd = recorder.tapStreamDescription {
        print(String(format: "tap object claims: %.0f Hz, %u ch", asbd.mSampleRate, asbd.mChannelsPerFrame))
    }
    if let f = recorder.captureFormat {
        print(String(format: "actually capturing: %.0f Hz, %u ch, %@",
                     f.sampleRate, f.channelCount, f.isInterleaved ? "interleaved" : "non-interleaved"))
    }
    print("rate candidates:")
    for (k, v) in recorder.formatDiagnostics.sorted(by: { $0.key < $1.key }) {
        print("   " + k.padded(to: 34) + " " + v.fixed(0))
    }
    if let c = recorder.calibration {
        print(String(format: "calibration: claimed %.0f, nominal %.0f, measured %.0f -> chose %.0f (%@)",
                     c.claimedRate, c.nominalRate, c.measuredRate, c.chosenRate, c.source))
    }
    Thread.sleep(forTimeInterval: seconds)
    try recorder.stop()
    let wall = Date().timeIntervalSince(wallStart)

    capturedLock.lock()
    let samples = captured
    capturedLock.unlock()

    let audioSeconds = Double(samples.count) / 16_000
    var peak: Float = 0
    var sumSquares: Double = 0
    for s in samples { peak = max(peak, abs(s)); sumSquares += Double(s) * Double(s) }
    let rms = samples.isEmpty ? 0 : sqrt(sumSquares / Double(samples.count))

    print("")
    print(String(format: "wall clock      %.2f s", wall))
    print(String(format: "16 kHz frames   %d", samples.count))
    print(String(format: "audio duration  %.2f s", audioSeconds))
    print(String(format: "ratio           %.3f  %@", audioSeconds / wall,
                 abs(audioSeconds / wall - 1) < 0.05 ? "OK" : "*** RATE MISMATCH ***"))
    let ch = Double(recorder.captureFormat?.channelCount ?? 1)
    let measuredRate = Double(recorder.rawFloatsReceived) / ch / wall
    print(String(format: "raw floats in   %d", recorder.rawFloatsReceived))
    print(String(format: "MEASURED rate   %.0f Hz across %.0f ch  (reported %.0f Hz)",
                 measuredRate, ch, recorder.captureFormat?.sampleRate ?? 0))
    print(String(format: "dropped frames  %d", recorder.droppedFrames))
    print(String(format: "recalibrations  %d  (rate re-measured %d time(s))", recorder.recalibrationCount, recorder.rateCheckCount))
    print(String(format: "peak            %.4f", peak))
    print(String(format: "rms             %.5f  %@", rms, rms > 0.0005 ? "(signal present)" : "(silent)"))

    if let out = option("write") {
        try WAV.write(samples: samples, sampleRate: 16_000, to: URL(fileURLWithPath: (out as NSString).expandingTildeInPath))
        print("wrote \(out)")
    }

case "vadtest":
    // Show what the standalone VAD actually finds, and how it groups into chunks.
    guard let path = positional(0) else { fail("usage: kulak vadtest <audio-file>") }
    guard let vadPath = models.vadPath() else { fail("Silero VAD model not installed") }
    let a = try WAV.readAnyAsMono16k(URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
    print("audio: \(a.duration.fixed(1))s, \(a.samples.count) samples @ \(Int(a.sampleRate)) Hz")
    guard let seg = VADSegmenter(modelPath: vadPath) else { fail("could not init VAD from \(vadPath)") }
    let opts = VADSegmenter.Options(threshold: Float(option("vad-threshold", default: "0.35")!) ?? 0.35,
                                    speechPadMs: Int(option("vad-pad", default: "400")!) ?? 400)
    let regions = seg.regions(in: a.samples, options: opts)
    print("speech regions: \(regions.count), total \(regions.reduce(0.0){ $0 + $1.duration }.fixed(1))s")
    for (i, r) in regions.prefix(20).enumerated() {
        print("  [\(i)] \(r.start.fixed(2))s -> \(r.end.fixed(2))s  (\(r.duration.fixed(2))s)")
    }
    let chunks = VADSegmenter.groupIntoChunks(regions)
    print("chunks: \(chunks.count)")
    for (i, c) in chunks.enumerated() {
        print("  [\(i)] \(c.start.fixed(2))s -> \(c.end.fixed(2))s  (\(c.duration.fixed(2))s)")
    }

case "diartest":
    // Pairwise voice-fingerprint distances between audio files, for tuning the
    // clustering threshold against real voices instead of guessing at it.
    let files = rest.filter { !$0.hasPrefix("--") }
    guard files.count >= 2 else { fail("usage: kulak diartest <a.wav> <b.wav> [more...]") }
    let extractor = MFCCExtractor()
    var names: [String] = []
    var embeddings: [[Float]] = []
    for f in files {
        let a = try WAV.readAnyAsMono16k(URL(fileURLWithPath: (f as NSString).expandingTildeInPath))
        guard let e = extractor.embedding(for: a.samples) else { print("no embedding for \(f)"); continue }
        names.append((f as NSString).lastPathComponent.replacingOccurrences(of: ".wav", with: ""))
        embeddings.append(e)
    }
    print("cosine distance (0 = same voice, 1 = orthogonal)")
    print("".padded(to: 17) + names.map { $0.padded(to: 15) }.joined())
    for i in embeddings.indices {
        var row = names[i].padded(to: 17)
        for j in embeddings.indices {
            row += Double(SpeakerDiarizer.cosineDistance(embeddings[i], embeddings[j])).fixed(3).padded(to: 15)
        }
        print(row)
    }

case "processes":
    let all = try AudioProcesses.all()
    print("objID".padded(to: 8) + " " + "pid".padded(to: 8) + " " + "bundle".padded(to: 46) + " playing")
    for p in all.sorted(by: { ($0.bundleID ?? "") < ($1.bundleID ?? "") }) {
        print(String(p.objectID).padded(to: 8) + " " + String(p.pid).padded(to: 8)
              + " " + (p.bundleID ?? "(none)").padded(to: 46)
              + " " + (p.isRunningOutput ? "yes" : ""))
    }

case "detect":
    if let tab = MeetDetector.findMeetTab() {
        print("Meet tab found in \(tab.browser)")
        print("  code   \(tab.code ?? "-")")
        print("  title  \(tab.title ?? "-")")
        print("  url    \(tab.url ?? "-")")
    } else {
        print("No Google Meet tab visible.")
        print("(If Automation permission is denied, tabs cannot be read; audio-based detection still works.)")
    }
    let hosts = try AudioProcesses.matching(bundleFragments: ProcessTapRecorder.meetingHostBundleFragments)
    print("Browser processes: \(hosts.count), playing audio: \(hosts.filter(\.isRunningOutput).count)")

case "models":
    if let installID = option("install") {
        guard let descriptor = ModelCatalog.byID(installID) else {
            fail("unknown model '\(installID)'. Known: " + ModelCatalog.all.map(\.id).joined(separator: ", "))
        }
        if models.isInstalled(descriptor) { print("already installed"); break }
        print("Downloading \(descriptor.displayName) (\(String(format: "%.2f", descriptor.gigabytes)) GB)")
        let semaphore = DispatchSemaphore(value: 0)
        var failure: String?
        _ = models.download(descriptor) { state in
            switch state {
            case .progress(let p, let written, let total):
                let bar = Int(p * 40)
                FileHandle.standardError.write(Data("\r[\(String(repeating: "=", count: bar))\(String(repeating: " ", count: 40 - bar))] \(Int(p * 100))%  \(written / 1_000_000)/\(total / 1_000_000) MB".utf8))
            case .finished:
                FileHandle.standardError.write(Data("\n".utf8))
                semaphore.signal()
            case .failed(let m):
                failure = m
                semaphore.signal()
            }
        }
        semaphore.wait()
        if let failure { fail(failure) }
        print("done -> \(models.url(for: descriptor).path)")
    } else {
        for m in ModelCatalog.all {
            print(String(format: "%-24s %6.2f GB  %@  %@",
                         (m.id as NSString).utf8String!, m.gigabytes,
                         models.isInstalled(m) ? "[installed]" : "[missing]  ",
                         m.blurb))
        }
    }

case "transcribe":
    guard let path = positional(0) else { fail("usage: kulak transcribe <audio-file> [--lang tr,en|auto] [--model id] [--format md|srt|vtt|txt|json] [--diarize]") }
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    guard FileManager.default.fileExists(atPath: url.path) else { fail("no such file: \(url.path)") }

    let engine = try loadEngine()
    let audio = try WAV.readAnyAsMono16k(url)
    FileHandle.standardError.write(Data("model \(engine.modelName), \(String(format: "%.1f", audio.duration))s of audio\n".utf8))

    var options = WhisperEngine.Options.archival
    let languages = languageSelectionOption()
    let lang = languages?.storageString ?? "auto"
    // The engine reads a multi-code string as an allowed set and a single code as a
    // pinned language, so one assignment covers "tr", "tr,en" and "auto".
    options.language = languages?.storageString
    options.vadModelPath = models.vadPath()
    options.useVAD = !flag("no-vad") && models.vadPath() != nil
    if let vocab = option("vocabulary") { options.initialPrompt = vocab }
    if let t = option("vad-threshold"), let v = Float(t) { options.vadThreshold = v }
    if let p = option("vad-pad"), let v = Int(p) { options.vadSpeechPadMs = v }
    if flag("translate") { options.translateToEnglish = true }

    let started = Date()
    // Mixed-language chunking is the right default when the language is not pinned,
    // because one whisper_full call commits to a single language for the whole file.
    // Nothing to decide when exactly one language is allowed; every other case has a
    // language decision per chunk, restricted to the set when there is one.
    let useMixed = !flag("single-language") && !(languages?.isSingle ?? false)
    var segments: [TranscriptSegment]
    if useMixed {
        segments = try engine.transcribeMixedLanguage(samples: audio.samples,
                                                      options: options,
                                                      vadModelPath: models.vadPath()) { p in
            FileHandle.standardError.write(Data("\rdecoding \(Int(p * 100))%   ".utf8))
        }
    } else {
        segments = try engine.transcribe(samples: audio.samples, options: options) { p in
            FileHandle.standardError.write(Data("\rdecoding \(Int(p * 100))%   ".utf8))
        }
    }
    FileHandle.standardError.write(Data("\r".utf8))
    let elapsed = Date().timeIntervalSince(started)

    if flag("diarize") {
        segments = SpeakerDiarizer.assignSpeakers(to: segments, audio: audio.samples, sampleRate: audio.sampleRate)
    } else {
        segments = segments.map { var s = $0; s.speaker = "Speaker"; return s }
    }

    var transcript = Transcript(title: url.deletingPathExtension().lastPathComponent,
                                startedAt: Date(),
                                endedAt: Date(),
                                segments: segments,
                                model: engine.modelName,
                                languageMode: lang)
    transcript.participants = Array(Set(segments.map(\.speaker))).sorted()

    let formatName = option("format", default: "md")!
    guard let format = TranscriptFormat(rawValue: formatName) else {
        fail("unknown format '\(formatName)'. Known: " + TranscriptFormat.allCases.map(\.rawValue).joined(separator: ", "))
    }
    print(try TranscriptExporter.export(transcript, as: format))
    FileHandle.standardError.write(Data(String(format: "\n%.1fs audio in %.1fs (%.1fx realtime), %d segments\n",
                                               audio.duration, elapsed,
                                               elapsed > 0 ? audio.duration / elapsed : 0,
                                               segments.count).utf8))

case "record":
    let seconds = Double(option("seconds", default: "0")!) ?? 0
    let engine = try loadEngine()
    let title = option("title") ?? MeetDetector.findMeetTab()?.title ?? "Meeting"

    var config = RecordingSession.Configuration(title: title.isEmpty ? "Meeting" : title,
                                                outputDirectory: defaultOutputDirectory())
    // RecordingSession still carries this as a string; the engine parses it back into a
    // LanguageSelection, so "tr,en" works here without the session knowing about sets.
    config.languageMode = languageSelectionOption()?.storageString ?? "auto"
    config.captureMicrophone = !flag("no-mic")
    config.captureSystemAudio = !flag("no-system")
    config.liveTranscription = !flag("no-live")
    config.finalPass = !flag("no-final")
    config.diarizeRemote = !flag("no-diarize")
    if let v = option("vocabulary") { config.vocabulary = v.components(separatedBy: ",") }

    let session = RecordingSession(configuration: config, engine: engine, vadModelPath: models.vadPath())
    session.onLiveSegment = { seg in
        let who = seg.channel == .local ? "me " : "them"
        print("[\(TranscriptExporter.humanTimestamp(seg.start))] \(who) | \(seg.text)")
    }
    session.onFinalProgress = { p, stage in
        FileHandle.standardError.write(Data("\r\(stage): \(Int(p * 100))%    ".utf8))
    }

    if !config.captureMicrophone {
        // no prompt needed
    } else if MicrophoneRecorder.authorizationStatus != .authorized {
        let semaphore = DispatchSemaphore(value: 0)
        var granted = false
        Task { granted = await MicrophoneRecorder.requestAccess(); semaphore.signal() }
        semaphore.wait()
        if !granted { fail("microphone permission denied. System Settings > Privacy & Security > Microphone") }
    }

    try session.start()
    print("Recording. \(seconds > 0 ? "Stopping in \(Int(seconds))s." : "Press Ctrl-C to stop.")")

    let stopSignal = DispatchSemaphore(value: 0)
    let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    source.setEventHandler { stopSignal.signal() }
    source.resume()
    signal(SIGINT, SIG_IGN)

    if seconds > 0 {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { stopSignal.signal() }
    }
    DispatchQueue.global().async {
        stopSignal.wait()
        do {
            FileHandle.standardError.write(Data("\nfinalising...\n".utf8))
            let result = try session.stop()
            print("")
            for f in result.files { print("wrote \(f.path)") }
            if let a = result.localAudio { print("audio \(a.path)") }
            if let a = result.remoteAudio { print("audio \(a.path)") }
            let talk = result.transcript.talkTimeBySpeaker
            if !talk.isEmpty {
                print("talk time: " + talk.map { "\($0.speaker) \(Int($0.share * 100))%" }.joined(separator: ", "))
            }
            // ggml's Metal device is torn down by a static destructor at exit() and
            // asserts if a whisper context is still holding residency sets:
            //   GGML_ASSERT([rsets->data count] == 0) failed
            // Everything is already written to disk, so flush and leave without
            // running static destructors. The kernel reclaims the rest.
            fflush(nil)
            _exit(0)
        } catch {
            fail(error.localizedDescription)
        }
    }
    dispatchMain()

case "help", "--help", "-h":
    print("""
    kulak - local meeting transcription, open source models only

    USAGE
      kulak doctor                       check permissions, models and audio capture
      kulak models [--install <id>]      list or download models
      kulak processes                    list every process Core Audio can see
      kulak detect                       show what Google Meet tab is open
      kulak transcribe <file> [options]  transcribe an audio file
      kulak record [options]             record and transcribe a meeting
      kulak bench [options]              measure word error rate on the test corpus

    COMMON OPTIONS
      --lang tr,en           the languages the audio is in, comma separated.
                             One code pins it; several restrict detection to those
                             and drop anything written in another script.
                             "auto" (the default) detects over all 99 Whisper
                             languages, which is what puts Japanese in a Turkish
                             meeting. Examples: --lang tr  --lang tr,en  --lang tr,en,de
      --model <id>           large-v3-q5_0 | large-v3 | large-v3-turbo-q5_0
      --out <dir>            output directory, default ~/Documents/Kulak
      --cpu                  disable Metal
      --format md|srt|vtt|txt|json
      --diarize              split the audio into speakers
      --translate            translate to English instead of transcribing verbatim
      --vocabulary "a,b,c"   names and jargon to spell correctly

    RECORD OPTIONS
      --seconds N            stop automatically after N seconds
      --title "..."          meeting title, default read from the browser tab
      --no-mic               do not record the microphone
      --no-system            do not record the meeting audio
      --no-live              skip the live preview, transcribe only at the end
      --no-final             skip the accurate final pass
    """)

case "bench":
    // Default stays auto: the benchmark measures the detector across tr/de/en, and
    // restricting it would be measuring the restriction instead.
    try runBenchmark(models: models,
                     modelIDs: (option("models") ?? "large-v3-q5_0").components(separatedBy: ","),
                     limit: Int(option("limit", default: "0")!) ?? 0,
                     useGPU: !flag("cpu"),
                     jsonOut: option("json"),
                     allowedLanguages: languageSelectionOption()?.allowed,
                     vadOverride: flag("no-vad") ? false : nil,
                     vadThreshold: option("vad-threshold").flatMap { Float($0) },
                     vadPad: option("vad-pad").flatMap { Int($0) })

default:
    fail("unknown command '\(command)'. Try: kulak help")
}
