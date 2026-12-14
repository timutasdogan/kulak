import Foundation
import CWhisper
import OSLog

/// Wraps whisper.cpp. One engine owns one loaded model and serialises access,
/// because a whisper_context is not safe to drive from two threads at once.
public final class WhisperEngine: @unchecked Sendable {

    public struct Options: Sendable {
        /// ISO 639-1 code, or nil for auto-detect.
        ///
        /// A `LanguageSelection.storageString` is also accepted here ("tr,en"), because
        /// RecordingSession still carries the language as a plain string. When it holds
        /// more than one code it is read as an allowed set rather than a pinned
        /// language, so nothing ever hands whisper.cpp a code it cannot resolve.
        public var language: String?
        /// The languages this meeting is allowed to be in. When set, language detection
        /// is an argmax over these only, and any segment written in a script none of
        /// them uses is dropped. nil means the old behaviour: all 99 languages.
        public var allowedLanguages: Set<String>?
        /// Translate to English instead of transcribing verbatim. Off by default:
        /// the point of this app is to keep Turkish Turkish.
        public var translateToEnglish: Bool
        public var threads: Int
        public var beamSize: Int
        /// Run whisper.cpp's built-in Silero VAD before decoding. This is the single
        /// biggest lever against Whisper inventing text during silence.
        public var useVAD: Bool
        public var vadModelPath: String?
        public var vadThreshold: Float
        /// Audio kept either side of a detected speech region. Too small and the
        /// leading consonant of the first word is cut off, which Whisper cannot
        /// recover from because it never sees it.
        public var vadSpeechPadMs: Int
        public var vadMinSpeechMs: Int
        public var vadMinSilenceMs: Int
        /// Domain vocabulary and spelling hints fed to the decoder.
        public var initialPrompt: String?
        /// Segments whose no-speech probability exceeds this are dropped.
        public var noSpeechDropThreshold: Double
        /// Segments whose mean token probability falls below this are dropped entirely.
        public var minConfidence: Double
        /// Strip known Whisper filler hallucinations (YouTube subtitle boilerplate).
        public var filterHallucinations: Bool
        public var maxSegmentCharacters: Int
        public var tokenTimestamps: Bool
        /// Bring quiet audio up to a normal level before decoding.
        ///
        /// Whisper handles level variation better than Silero does, but not perfectly:
        /// a passage peaking around 0.006 makes its no-speech probability spike and the
        /// segment gets discarded. A quiet participant on a call is a real situation,
        /// and scaling is lossless, so this is on by default.
        public var normaliseQuietAudio: Bool

        public init(language: String? = nil,
                    allowedLanguages: Set<String>? = nil,
                    translateToEnglish: Bool = false,
                    threads: Int = max(4, ProcessInfo.processInfo.activeProcessorCount - 2),
                    beamSize: Int = 5,
                    useVAD: Bool = true,
                    vadModelPath: String? = nil,
                    vadThreshold: Float = 0.35,
                    vadSpeechPadMs: Int = 400,
                    vadMinSpeechMs: Int = 120,
                    vadMinSilenceMs: Int = 350,
                    initialPrompt: String? = nil,
                    noSpeechDropThreshold: Double = 0.85,
                    minConfidence: Double = 0.0,
                    filterHallucinations: Bool = true,
                    maxSegmentCharacters: Int = 0,
                    tokenTimestamps: Bool = true,
                    normaliseQuietAudio: Bool = true) {
            self.language = language
            self.allowedLanguages = allowedLanguages
            self.translateToEnglish = translateToEnglish
            self.threads = threads
            self.beamSize = beamSize
            self.useVAD = useVAD
            self.vadModelPath = vadModelPath
            self.vadThreshold = vadThreshold
            self.vadSpeechPadMs = vadSpeechPadMs
            self.vadMinSpeechMs = vadMinSpeechMs
            self.vadMinSilenceMs = vadMinSilenceMs
            self.initialPrompt = initialPrompt
            self.noSpeechDropThreshold = noSpeechDropThreshold
            self.minConfidence = minConfidence
            self.filterHallucinations = filterHallucinations
            self.maxSegmentCharacters = maxSegmentCharacters
            self.tokenTimestamps = tokenTimestamps
            self.normaliseQuietAudio = normaliseQuietAudio
        }

        /// Tuning for a live meeting: smaller beam so a chunk keeps up with the clock.
        public static var live: Options {
            var o = Options()
            o.beamSize = 2
            o.useVAD = false      // the live path does its own segmentation
            return o
        }

        /// Tuning for the final pass over the whole recording: quality over speed.
        public static var archival: Options {
            var o = Options()
            o.beamSize = 5
            o.useVAD = true
            return o
        }
    }

    public enum EngineError: LocalizedError {
        case modelNotFound(String)
        case modelLoadFailed(String)
        case transcriptionFailed(Int32)
        case cancelled
        case emptyAudio
        case unknownLanguages([String])

        public var errorDescription: String? {
            switch self {
            case .modelNotFound(let p): return "Model file not found at \(p)"
            case .modelLoadFailed(let p): return "whisper.cpp could not load the model at \(p). The file may be truncated; re-download it."
            case .transcriptionFailed(let c): return "whisper_full failed with code \(c)"
            case .cancelled: return "Transcription cancelled."
            case .emptyAudio: return "No audio to transcribe."
            case .unknownLanguages(let codes):
                let list = codes.sorted().joined(separator: ", ")
                return "Whisper does not know \(codes.count == 1 ? "the language code" : "these language codes"): \(list). Use ISO 639-1 codes such as tr, en, de."
            }
        }
    }

    private let log = Logger(subsystem: "com.timu.kulak", category: "Whisper")
    private var ctx: OpaquePointer?
    private let lock = NSLock()
    private var cancelFlag = false
    /// True while a multi-chunk run owns the cancel flag, so the per-chunk
    /// transcribe() calls do not reset a cancellation that was just requested.
    private var inBatch = false

    public let modelPath: String
    public let modelName: String
    public private(set) var usesGPU: Bool

    /// Load a model. Metal is used unless `useGPU` is false.
    public init(modelPath: String, useGPU: Bool = true, flashAttention: Bool = true) throws {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw EngineError.modelNotFound(modelPath)
        }
        self.modelPath = modelPath
        self.modelName = (modelPath as NSString).lastPathComponent
        self.usesGPU = useGPU

        var cparams = whisper_context_default_params()
        cparams.use_gpu = useGPU
        cparams.flash_attn = flashAttention
        // DTW gives noticeably steadier word timestamps than the heuristic path.
        cparams.dtw_token_timestamps = false

        guard let c = whisper_init_from_file_with_params(modelPath, cparams) else {
            throw EngineError.modelLoadFailed(modelPath)
        }
        self.ctx = c
        log.info("loaded \(self.modelName, privacy: .public) gpu=\(useGPU)")
    }

    deinit {
        if let ctx { whisper_free(ctx) }
    }

    /// Quiet whisper.cpp's stderr chatter so it does not pollute app logs.
    public static func silenceLibraryLogging() {
        whisper_log_set({ _, _, _ in }, nil)
    }

    public static var systemInfo: String {
        String(cString: whisper_print_system_info())
    }

    public func cancel() {
        lock.lock(); cancelFlag = true; lock.unlock()
    }

    // MARK: - Language plan

    /// What a set of `Options` actually asks the decoder to do about language.
    private struct LanguagePlan {
        /// Code handed to whisper_full, or nil to let it detect for itself.
        var pinned: String?
        /// The languages detection and the script check are restricted to.
        /// Empty means no restriction was asked for.
        var allowed: Set<String>
        /// The allowed languages in the order the caller wrote them. Used only when
        /// detection itself fails, where the caller's first choice beats alphabetical.
        var orderedAllowed: [String] = []

        /// The set the script check judges against: an explicit allowed set if there is
        /// one, otherwise the single pinned language, because pinning Turkish is also a
        /// statement that Japanese is not expected.
        var scriptScope: Set<String> {
            if !allowed.isEmpty { return allowed }
            if let pinned { return [pinned] }
            return []
        }
    }

    /// Reject codes whisper.cpp cannot resolve, by name, before any audio is touched.
    private func validateLanguageCodes(_ codes: [String]) throws {
        let unknown = codes.filter { whisper_lang_id($0) < 0 }
        guard unknown.isEmpty else {
            throw EngineError.unknownLanguages(Array(Set(unknown)).sorted())
        }
    }

    private func languagePlan(for options: Options) throws -> LanguagePlan {
        var allowed = options.allowedLanguages.map { Set($0.map { $0.lowercased() }) } ?? []
        var ordered = allowed.sorted()
        var pinned: String?

        if let raw = options.language?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let lowered = raw.lowercased()
            if lowered == "auto" {
                // Detection, restricted if an allowed set came in alongside.
            } else if lowered.contains(",") {
                // RecordingSession still carries the selection as a string. Read it as
                // a set: "tr,en" is not a language whisper_lang_id could ever resolve.
                let selection = LanguageSelection(storageString: lowered)
                allowed.formUnion(selection.allowed)
                ordered = selection.codes + ordered.filter { !selection.allowed.contains($0) }
            } else {
                pinned = lowered
            }
        }
        // One allowed language leaves nothing to detect.
        if pinned == nil, allowed.count == 1 { pinned = allowed.first }

        try validateLanguageCodes(Array(allowed) + (pinned.map { [$0] } ?? []))
        return LanguagePlan(pinned: pinned, allowed: allowed, orderedAllowed: ordered)
    }

    // MARK: - Transcription

    /// Transcribe 16 kHz mono float samples.
    ///
    /// - Parameters:
    ///   - samples: 16 kHz mono PCM in -1...1
    ///   - options: decoding configuration
    ///   - timeOffset: added to every returned timestamp, so a chunk taken from the
    ///     middle of a meeting reports absolute meeting time
    ///   - progress: 0...1, called on the transcription thread
    public func transcribe(samples: [Float],
                           options: Options = .archival,
                           timeOffset: TimeInterval = 0,
                           progress: (@Sendable (Double) -> Void)? = nil) throws -> [TranscriptSegment] {
        guard !samples.isEmpty else { throw EngineError.emptyAudio }
        // whisper needs at least a sliver of audio; pad very short clips to 1 s of silence
        // rather than letting the encoder read past the end.
        var input = samples
        if options.normaliseQuietAudio {
            var peak: Float = 0
            for s in input { peak = max(peak, abs(s)) }
            // Only lift; never pull loud audio down, and never amplify pure noise.
            if peak > 1e-5 && peak < 0.15 {
                let gain = min(40, 0.35 / peak)
                input = input.map { max(-1, min(1, $0 * gain)) }
            }
        }
        if input.count < 16_000 {
            input.append(contentsOf: [Float](repeating: 0, count: 16_000 - input.count))
        }

        // Resolve the language BEFORE taking the lock: detectLanguage takes the same
        // lock and NSLock is not recursive.
        var plan = try languagePlan(for: options)
        if plan.pinned == nil, !plan.allowed.isEmpty {
            // whisper_full must never be asked to auto-detect once the meeting's
            // languages are known: "auto" reopens the argmax over all 99 languages that
            // put Japanese in a Turkish meeting in the first place.
            let detected = try? detectLanguage(samples: input, allowed: plan.allowed)
            plan.pinned = detected?.code ?? plan.orderedAllowed.first
        }

        lock.lock()
        defer { lock.unlock() }
        if !inBatch { cancelFlag = false }
        guard let ctx else { throw EngineError.modelLoadFailed(modelPath) }

        var params = whisper_full_default_params(options.beamSize > 1 ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
        params.n_threads = Int32(options.threads)
        params.translate = options.translateToEnglish
        // Do NOT carry decoded text from a previous whisper_full call into this one.
        //
        // With no_context = false, whisper.cpp primes the decoder with the last call's
        // transcript. Across independent audio that is catastrophic and silent: in the
        // benchmark, four unrelated English clips came back as a verbatim copy of an
        // earlier clip, and one English clip was transcribed into German. In the live
        // path, where every chunk is a separate call, it would let one chunk's text
        // contaminate the rest of the meeting.
        //
        // This only clears carry-over BETWEEN calls. Inside a single call, whisper
        // still conditions each 30-second window on the previous one, which is the
        // context that actually helps.
        params.no_context = true
        params.single_segment = false
        params.print_special = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.token_timestamps = options.tokenTimestamps
        params.max_len = Int32(options.maxSegmentCharacters)
        params.split_on_word = options.maxSegmentCharacters > 0
        params.beam_search.beam_size = Int32(max(1, options.beamSize))
        params.greedy.best_of = Int32(max(1, options.beamSize))
        params.suppress_blank = true
        params.suppress_nst = true                   // suppress non-speech tokens like (music)
        params.temperature = 0.0
        params.temperature_inc = 0.2                 // fallback ladder on decode failure
        params.entropy_thold = 2.4
        params.logprob_thold = -1.0
        params.no_speech_thold = 0.6

        // Language. Held as C strings for the duration of the call.
        // The plan has already turned an allowed set into a concrete code, so "auto"
        // only survives here when no language restriction was asked for at all.
        var langBuffer: [CChar]? = nil
        langBuffer = Array((plan.pinned ?? "auto").utf8CString)
        params.detect_language = false               // "auto" already triggers detection

        var promptBuffer: [CChar]? = nil
        if let p = options.initialPrompt, !p.isEmpty {
            promptBuffer = Array(p.utf8CString)
        }

        var vadBuffer: [CChar]? = nil
        if options.useVAD, let vadPath = options.vadModelPath,
           FileManager.default.fileExists(atPath: vadPath) {
            params.vad = true
            vadBuffer = Array(vadPath.utf8CString)
            var vp = whisper_vad_default_params()
            vp.threshold = options.vadThreshold
            vp.min_speech_duration_ms = Int32(options.vadMinSpeechMs)
            vp.min_silence_duration_ms = Int32(options.vadMinSilenceMs)
            vp.max_speech_duration_s = 28.0
            vp.speech_pad_ms = Int32(options.vadSpeechPadMs)
            vp.samples_overlap = 0.25
            params.vad_params = vp
        } else {
            params.vad = false
        }

        // Progress and abort are plain C function pointers, so state travels through
        // a context box rather than a capturing closure.
        final class CallbackBox {
            let progress: (@Sendable (Double) -> Void)?
            var shouldAbort: () -> Bool
            init(progress: (@Sendable (Double) -> Void)?, shouldAbort: @escaping () -> Bool) {
                self.progress = progress
                self.shouldAbort = shouldAbort
            }
        }
        let box = CallbackBox(progress: progress, shouldAbort: { [weak self] in
            guard let self else { return true }
            return self.cancelFlag
        })
        let boxPtr = Unmanaged.passUnretained(box).toOpaque()

        if progress != nil {
            params.progress_callback = { _, _, value, userData in
                guard let userData else { return }
                let b = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                b.progress?(Double(value) / 100.0)
            }
            params.progress_callback_user_data = boxPtr
        }
        params.abort_callback = { userData in
            guard let userData else { return false }
            let b = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
            return b.shouldAbort()
        }
        params.abort_callback_user_data = boxPtr

        let result: Int32 = withExtendedLifetime((langBuffer, promptBuffer, vadBuffer, box)) {
            langBuffer!.withUnsafeBufferPointer { langPtr -> Int32 in
                params.language = langPtr.baseAddress
                let runWithPrompt: (UnsafePointer<CChar>?) -> Int32 = { promptPtr in
                    params.initial_prompt = promptPtr
                    let runWithVAD: (UnsafePointer<CChar>?) -> Int32 = { vadPtr in
                        if vadPtr != nil { params.vad_model_path = vadPtr }
                        return input.withUnsafeBufferPointer { audio in
                            whisper_full(ctx, params, audio.baseAddress, Int32(audio.count))
                        }
                    }
                    if let vadBuffer {
                        return vadBuffer.withUnsafeBufferPointer { runWithVAD($0.baseAddress) }
                    }
                    return runWithVAD(nil)
                }
                if let promptBuffer {
                    return promptBuffer.withUnsafeBufferPointer { runWithPrompt($0.baseAddress) }
                }
                return runWithPrompt(nil)
            }
        }

        if cancelFlag { throw EngineError.cancelled }
        guard result == 0 else { throw EngineError.transcriptionFailed(result) }

        // Whisper reports the language it settled on for the whole call.
        let langID = whisper_full_lang_id(ctx)
        let detected: String? = langID >= 0 ? String(cString: whisper_lang_str(langID)) : nil

        let scriptScope = plan.scriptScope
        var out: [TranscriptSegment] = []
        let n = whisper_full_n_segments(ctx)
        for i in 0..<n {
            guard let raw = whisper_full_get_segment_text(ctx, i) else { continue }
            let text = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            // whisper timestamps are in centiseconds
            let t0 = TimeInterval(whisper_full_get_segment_t0(ctx, i)) / 100.0
            let t1 = TimeInterval(whisper_full_get_segment_t1(ctx, i)) / 100.0
            let noSpeech = Double(whisper_full_get_segment_no_speech_prob(ctx, i))

            // Mean token probability, skipping special tokens which are always ~1.0
            var probSum = 0.0
            var probCount = 0
            let tokenCount = whisper_full_n_tokens(ctx, i)
            for t in 0..<tokenCount {
                let td = whisper_full_get_token_data(ctx, i, t)
                if td.id >= whisper_token_eot(ctx) { continue }
                probSum += Double(td.p)
                probCount += 1
            }
            let confidence = probCount > 0 ? probSum / Double(probCount) : 0.0

            if noSpeech > options.noSpeechDropThreshold { continue }
            if confidence < options.minConfidence { continue }
            if options.filterHallucinations,
               HallucinationFilter.isLikelyHallucination(text, language: detected, duration: t1 - t0) { continue }
            // A line written in a script none of the meeting's languages uses is not
            // something anyone in the meeting said, whatever the decoder's confidence.
            if !ScriptCheck.isPlausible(text, allowedLanguages: scriptScope) {
                log.info("dropped foreign-script segment: \(text, privacy: .public)")
                continue
            }

            out.append(TranscriptSegment(
                start: t0 + timeOffset,
                end: t1 + timeOffset,
                text: text,
                language: detected,
                confidence: confidence,
                noSpeechProbability: noSpeech))
        }
        return out
    }

    /// Transcribe a recording whose language changes partway through.
    ///
    /// `whisper_full` commits to a single language for the entire call. On a meeting
    /// that moves between Turkish, German and English, that means the languages it did
    /// not pick get mangled or dropped outright: on the trilingual test fixture, a
    /// single whole-file call returned only 80 seconds of the 138 seconds actually
    /// spoken.
    ///
    /// So the audio is cut on silence into chunks first, and each chunk is decoded on
    /// its own with its own language decision. Chunks are kept long enough (6 to 25
    /// seconds) that detection is reliable and Whisper still has context to work with.
    ///
    /// - Parameters:
    ///   - vadModelPath: required. Without it there is nothing to cut on, and the call
    ///     falls back to a single ordinary pass.
    ///   - allowed: the meeting's languages. Per-region detection picks among these
    ///     only. A single allowed language is pinned outright, with no detection at all.
    ///     nil falls back to `options.allowedLanguages`, and if that is nil too, to the
    ///     old unrestricted argmax over all 99 languages.
    public func transcribeMixedLanguage(samples: [Float],
                                        options: Options = .archival,
                                        vadModelPath: String?,
                                        allowed: Set<String>? = nil,
                                        timeOffset: TimeInterval = 0,
                                        progress: (@Sendable (Double) -> Void)? = nil) throws -> [TranscriptSegment] {
        var options = options
        if let allowed { options.allowedLanguages = (options.allowedLanguages ?? []).union(allowed) }
        // Resolving here rather than per region means an unknown code fails before any
        // audio is decoded, and a single-language meeting never runs detection.
        let plan = try languagePlan(for: options)
        options.allowedLanguages = plan.allowed.isEmpty ? nil : plan.allowed
        options.language = plan.pinned

        guard let vadModelPath,
              let segmenter = VADSegmenter(modelPath: vadModelPath) else {
            return try transcribe(samples: samples, options: options, timeOffset: timeOffset, progress: progress)
        }

        let vadOptions = VADSegmenter.Options(threshold: options.vadThreshold,
                                              speechPadMs: options.vadSpeechPadMs)
        lock.lock(); cancelFlag = false; inBatch = true; lock.unlock()
        defer { lock.lock(); inBatch = false; lock.unlock() }

        let regions = segmenter.regions(in: samples, options: vadOptions)
        guard !regions.isEmpty else { return [] }

        // Label each speech region with a language, then merge neighbours that agree.
        // Chunk boundaries therefore land exactly where the language changes: a
        // monolingual meeting stays in long chunks with full context, and a meeting
        // that switches gets cut at the switch instead of on an arbitrary timer.
        var labelled: [(region: VADSegmenter.Region, language: String?)] = []
        for region in regions {
            lock.lock(); let cancelled = cancelFlag; lock.unlock()
            if cancelled { throw EngineError.cancelled }

            if let pinned = options.language {
                labelled.append((region, pinned))
                continue
            }
            // Detection on a fragment is a coin toss, so short regions stay unlabelled
            // and inherit from a neighbour below.
            guard region.duration >= 1.5 else {
                labelled.append((region, nil))
                continue
            }
            let from = max(0, Int(region.start * 16_000))
            let to = min(samples.count, Int(region.end * 16_000))
            guard to > from else { labelled.append((region, nil)); continue }
            let detected = try? detectLanguage(samples: Array(samples[from..<to]),
                                               allowed: plan.allowed.isEmpty ? nil : plan.allowed)
            // A low-confidence guess is worse than no guess.
            let language = (detected?.confidence ?? 0) >= 0.55 ? detected?.code : nil
            labelled.append((region, language))
        }

        // Fill unlabelled regions from the nearest labelled neighbour.
        var lastKnown: String? = labelled.first(where: { $0.language != nil })?.language
        for i in labelled.indices {
            if let l = labelled[i].language { lastKnown = l } else { labelled[i].language = lastKnown }
        }

        // Merge adjacent regions that share a language, capped so a chunk never exceeds
        // what Whisper handles comfortably in one call.
        struct Chunk { var start: TimeInterval; var end: TimeInterval; var language: String? }
        var chunks: [Chunk] = []
        for entry in labelled {
            if var last = chunks.last,
               last.language == entry.language,
               entry.region.end - last.start <= 25 {
                last.end = entry.region.end
                chunks[chunks.count - 1] = last
            } else {
                chunks.append(Chunk(start: entry.region.start, end: entry.region.end, language: entry.language))
            }
        }
        guard !chunks.isEmpty else { return [] }

        let languagesSeen = Set(chunks.compactMap(\.language))
        log.info("mixed-language: \(regions.count, privacy: .public) regions -> \(chunks.count, privacy: .public) chunks, languages \(languagesSeen.sorted().joined(separator: ","), privacy: .public)")

        var out: [TranscriptSegment] = []
        var chunkOptions = options
        // Boundaries already came from VAD; running it again inside each decode would
        // only trim the same edges twice.
        chunkOptions.useVAD = false

        let totalDuration = chunks.reduce(0.0) { $0 + ($1.end - $1.start) }
        var completed = 0.0

        for chunk in chunks {
            lock.lock(); let cancelled = cancelFlag; lock.unlock()
            if cancelled { throw EngineError.cancelled }

            // Pad a little either side: VAD trims tightly and Whisper decodes better
            // when a word is not flush against the edge of its buffer.
            let from = max(0, Int((chunk.start - 0.2) * 16_000))
            let to = min(samples.count, Int((chunk.end + 0.2) * 16_000))
            guard to > from else { continue }

            chunkOptions.language = chunk.language
            let segments = try transcribe(samples: Array(samples[from..<to]),
                                          options: chunkOptions,
                                          timeOffset: Double(from) / 16_000 + timeOffset)
            out.append(contentsOf: segments)

            completed += chunk.end - chunk.start
            progress?(totalDuration > 0 ? completed / totalDuration : 1)
        }

        // Whisper can report an end a fraction past the chunk it was given, and chunks
        // are padded outward by 200 ms. Neither should ever produce a transcript that
        // claims someone spoke after the recording stopped.
        let audioDuration = Double(samples.count) / 16_000 + timeOffset
        return out
            .map { segment in
                var s = segment
                s.start = max(timeOffset, min(s.start, audioDuration))
                s.end = max(s.start, min(s.end, audioDuration))
                return s
            }
            .filter { $0.end > $0.start }
            .sorted { $0.start < $1.start }
    }

    /// Detect the dominant language of a clip without decoding it.
    /// Returns the ISO code and the model's confidence.
    public func detectLanguage(samples: [Float]) throws -> (code: String, confidence: Double) {
        try detectLanguage(samples: samples, allowed: nil)
    }

    /// Detect the language of a clip, choosing only among `allowed`.
    ///
    /// whisper_lang_auto_detect fills a probability for every one of the 99 languages
    /// and returns the argmax over all of them. On two seconds of "hmm" or laughter that
    /// argmax is close to noise, which is how a Turkish meeting acquired Japanese
    /// segments at 0.99 confidence. Restricting the argmax to the languages the meeting
    /// is actually in removes the whole failure mode rather than filtering its output.
    ///
    /// Confidence is renormalised inside the allowed set, so it answers the question the
    /// caller is really asking — Turkish or English? — instead of reporting a small
    /// share of a distribution over languages nobody in the room speaks. It is therefore
    /// not comparable with the unrestricted number.
    ///
    /// - Parameter allowed: ISO 639-1 codes, or nil for the old behaviour.
    /// - Throws: `EngineError.unknownLanguages` naming any code whisper.cpp cannot
    ///   resolve, so a typo in a setting fails loudly instead of silently narrowing the
    ///   set to nothing.
    public func detectLanguage(samples: [Float],
                               allowed: Set<String>?) throws -> (code: String, confidence: Double) {
        guard !samples.isEmpty else { throw EngineError.emptyAudio }

        // Resolve ids before touching the model so a bad code is an error about the
        // code, not a mysterious detection failure.
        var allowedIDs: [(code: String, id: Int32)] = []
        if let allowed, !allowed.isEmpty {
            let normalised = allowed.map { $0.lowercased() }.sorted()
            try validateLanguageCodes(normalised)
            allowedIDs = normalised.map { (code: $0, id: whisper_lang_id($0)) }
        }

        lock.lock()
        defer { lock.unlock() }
        guard let ctx else { throw EngineError.modelLoadFailed(modelPath) }

        // The detector reads one 30 s window, so hand it at most that much.
        var window = Array(samples.prefix(16_000 * 30))
        if window.count < 16_000 { window.append(contentsOf: [Float](repeating: 0, count: 16_000 - window.count)) }

        let threads = Int32(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))
        let pcmResult = window.withUnsafeBufferPointer { buf -> Int32 in
            whisper_pcm_to_mel(ctx, buf.baseAddress, Int32(buf.count), threads)
        }
        guard pcmResult == 0 else { throw EngineError.transcriptionFailed(pcmResult) }

        let count = Int(whisper_lang_max_id()) + 1
        var probs = [Float](repeating: 0, count: count)
        let id = probs.withUnsafeMutableBufferPointer { p -> Int32 in
            whisper_lang_auto_detect(ctx, 0, threads, p.baseAddress)
        }
        guard id >= 0 else { throw EngineError.transcriptionFailed(id) }

        guard !allowedIDs.isEmpty else {
            let code = String(cString: whisper_lang_str(id))
            return (code, Double(probs[Int(id)]))
        }

        // Argmax inside the allowed set, with the probability renormalised over that
        // same set so 0.55 keeps meaning "clearly one of these two".
        var best = allowedIDs[0]
        var bestProb = -Float.greatestFiniteMagnitude
        var total: Double = 0
        for entry in allowedIDs {
            let index = Int(entry.id)
            guard index >= 0, index < probs.count else { continue }
            let p = probs[index]
            total += Double(p)
            if p > bestProb { bestProb = p; best = entry }
        }
        let confidence = total > 0 ? Double(bestProb) / total : 0
        return (best.code, min(1, max(0, confidence)))
    }
}
