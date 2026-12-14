import Foundation
import OSLog

/// What the session as a whole is doing, forwarded from the two recorders' own
/// health callbacks plus the session's own stop watchdog and silence guard.
///
/// Every case here answers a question that went unanswered on 2026-09-03: the
/// microphone died silently (`micLost`), the tap kept writing at 2x with nothing
/// saying so (`tapDrift`), and stopping itself blocked for 4.4 h with no sign of it
/// on screen (`stopTakingLong`). Nothing in this session may fail quietly again.
public enum SessionHealth: Sendable, Equatable {
    case micLost(String)
    case micRestarted(Int)
    case tapRecalibrated(from: Double, to: Double)
    case tapStalled
    case tapDrift(Double)
    /// Both channels have been under the noise floor this long.
    case silence(seconds: Double)
    /// Stopping has taken longer than 10 s. The writers are closed regardless; this
    /// is purely informational so the UI stops showing a frozen, silent "Working".
    case stopTakingLong(seconds: Double)
}

/// Runs one meeting end to end.
///
/// Two audio streams are captured independently: the microphone (that is the user,
/// with certainty) and the meeting audio coming out of the browser (that is everyone
/// else). Both go to disk immediately, both get a live transcript for the on-screen
/// preview, and when the meeting ends both are re-transcribed properly with VAD and
/// beam search. The second pass is what gets saved, because it has full context and
/// is meaningfully more accurate than anything produced under a live clock.
public final class RecordingSession: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var title: String
        public var outputDirectory: URL
        public var languageMode: String            // "auto", "tr", "en", "de"
        public var captureMicrophone: Bool
        public var captureSystemAudio: Bool
        public var liveTranscription: Bool
        /// Re-transcribe the whole recording at the end. Off makes stopping instant
        /// but leaves you with the lower-quality live text.
        public var finalPass: Bool
        /// Delete the WAV files once the transcript is written.
        public var deleteAudioWhenDone: Bool
        /// Names and jargon fed to the decoder so it spells them right.
        public var vocabulary: [String]
        public var speakerNameForLocal: String
        public var formats: [TranscriptFormat]
        /// Split the far-end audio into distinct speakers.
        public var diarizeRemote: Bool

        public init(title: String = "Meeting",
                    outputDirectory: URL,
                    languageMode: String = "auto",
                    captureMicrophone: Bool = true,
                    captureSystemAudio: Bool = true,
                    liveTranscription: Bool = true,
                    finalPass: Bool = true,
                    deleteAudioWhenDone: Bool = false,
                    vocabulary: [String] = [],
                    speakerNameForLocal: String = "Me",
                    formats: [TranscriptFormat] = [.markdown, .srt, .json],
                    diarizeRemote: Bool = true) {
            self.title = title
            self.outputDirectory = outputDirectory
            self.languageMode = languageMode
            self.captureMicrophone = captureMicrophone
            self.captureSystemAudio = captureSystemAudio
            self.liveTranscription = liveTranscription
            self.finalPass = finalPass
            self.deleteAudioWhenDone = deleteAudioWhenDone
            self.vocabulary = vocabulary
            self.speakerNameForLocal = speakerNameForLocal
            self.formats = formats
            self.diarizeRemote = diarizeRemote
        }
    }

    public enum State: Sendable, Equatable {
        case idle
        case recording
        case finalising(String)     // human-readable stage
        case finished
        case failed(String)
    }

    public struct Result: Sendable {
        public let transcript: Transcript
        public let files: [URL]
        public let localAudio: URL?
        public let remoteAudio: URL?
    }

    private let log = Logger(subsystem: "com.timu.kulak", category: "Session")
    private let config: Configuration
    private let engine: WhisperEngine
    private let vadModelPath: String?

    private var micRecorder: MicrophoneRecorder?
    private var tapRecorder: ProcessTapRecorder?
    private var localWriter: StreamingWAVWriter?
    private var remoteWriter: StreamingWAVWriter?
    private let localChunker = StreamingChunker()
    private let remoteChunker = StreamingChunker()
    private let localNoise = NoiseFloorTracker()
    private let remoteNoise = NoiseFloorTracker()

    /// One serial queue for all decoding, because a whisper context cannot be
    /// driven from two threads and the GPU is a single resource anyway.
    private let transcribeQueue = DispatchQueue(label: "com.timu.kulak.transcribe", qos: .userInitiated)
    /// Everything stop() does runs here, so a slow stop never touches the caller's
    /// thread (main, in the app) and the 10 s watchdog below can observe it from
    /// the outside without any risk of the two racing each other.
    private let stopQueue = DispatchQueue(label: "com.timu.kulak.session.stop")
    /// Guard evaluation (max duration, silence) runs on its own queue so it is never
    /// blocked behind a live transcription or a stop in progress.
    private let guardQueue = DispatchQueue(label: "com.timu.kulak.session.guards")
    private var guardTimer: DispatchSourceTimer?
    private var sessionGuards: SessionGuards!
    private let stateLock = NSLock()

    private var liveSegments: [TranscriptSegment] = []
    private var startDate = Date()
    /// Filename stamp for this recording, e.g. "2026-09-04-183417". Reused in the
    /// "kulak recover <stamp>" message so it points at the exact WAV pair.
    private var sessionStamp = ""
    private var cancelFinalPassRequested = false
    public private(set) var state: State = .idle
    /// Set by the caller before start() so the transcript can record where it came from.
    public var meetingURL: String?

    /// Fires as live segments arrive, on an arbitrary queue.
    public var onLiveSegment: (@Sendable (TranscriptSegment) -> Void)?
    public var onStateChange: (@Sendable (State) -> Void)?
    /// 0...1 during the final pass.
    public var onFinalProgress: (@Sendable (Double, String) -> Void)?
    /// Input level 0...1 for the two channels, for a meter in the UI.
    public var onLevels: (@Sendable (Float, Float) -> Void)?
    /// Typed health events: a recorder's own callbacks, translated, plus the
    /// silence guard and the stop watchdog. See `SessionHealth`.
    public var onHealth: (@Sendable (SessionHealth) -> Void)?
    /// Free-text notices that do not fit a typed case: guard warnings that are not
    /// alarming enough to be `SessionHealth`, and the runaway-speed message.
    public var onNotice: (@Sendable (String) -> Void)?
    /// The session decided on its own that it should stop (max duration, extended
    /// silence). The caller is expected to call stop() in response, exactly as if
    /// the user had pressed it, so every UI transition stays in one place.
    public var onAutoStopRequested: (@Sendable (String) -> Void)?

    public init(configuration: Configuration, engine: WhisperEngine, vadModelPath: String?) {
        self.config = configuration
        self.engine = engine
        self.vadModelPath = vadModelPath
    }

    // MARK: - State

    private func setState(_ new: State) {
        stateLock.lock(); state = new; stateLock.unlock()
        onStateChange?(new)
    }

    private var languageForDecoding: String? {
        config.languageMode == "auto" ? nil : config.languageMode
    }

    /// Names and domain words, given to Whisper as an initial prompt so it spells
    /// them consistently instead of guessing phonetically each time.
    private var initialPrompt: String? {
        guard !config.vocabulary.isEmpty else { return nil }
        return config.vocabulary.joined(separator: ", ") + "."
    }

    /// Seconds of audio actually written to disk so far, the max of the two writers.
    /// Compared against wall-clock elapsed, this is the one number that would have
    /// exposed the 2026-09-03 runaway while it was still happening.
    public var capturedSeconds: Double {
        max(localWriter?.duration ?? 0, remoteWriter?.duration ?? 0)
    }

    // MARK: - Recording

    public func start() throws {
        guard state == .idle else { return }
        startDate = Date()
        liveSegments.removeAll()
        localChunker.reset()
        remoteChunker.reset()
        localNoise.reset()
        remoteNoise.reset()
        cancelFinalPassRequested = false

        try FileManager.default.createDirectory(at: config.outputDirectory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter.filenameFormatter.string(from: startDate)
        sessionStamp = stamp

        if config.captureMicrophone {
            let url = config.outputDirectory.appendingPathComponent("\(stamp)-local.wav")
            let writer = try StreamingWAVWriter(url: url)
            localWriter = writer

            let mic = MicrophoneRecorder()
            wireMic(mic, writer: writer)
            micRecorder = mic
            try mic.start()
        }

        if config.captureSystemAudio {
            let url = config.outputDirectory.appendingPathComponent("\(stamp)-remote.wav")
            let writer = try StreamingWAVWriter(url: url)
            remoteWriter = writer

            let tap = try ProcessTapRecorder.forActiveMeeting()
            wireTap(tap, writer: writer)
            tapRecorder = tap
            do {
                try tap.start()
            } catch {
                // A missing system-audio grant should not cost the user their mic
                // recording; carry on with what we have and say so.
                log.error("system audio capture failed: \(error.localizedDescription, privacy: .public)")
                remoteWriter = nil
                tapRecorder = nil
                try? writer.close()
                try? FileManager.default.removeItem(at: url)
                if !config.captureMicrophone { throw error }
            }
        }

        guard micRecorder != nil || tapRecorder != nil else {
            throw AudioError.unsupported("neither microphone nor system audio could be captured")
        }

        let maxMinutes = UserDefaults.standard.object(forKey: "maxRecordingMinutes") as? Int ?? 240
        sessionGuards = SessionGuards(configuration: .init(maxRecordingMinutes: maxMinutes))
        startGuardTimer()

        setState(.recording)
    }

    private func wireMic(_ mic: MicrophoneRecorder, writer: StreamingWAVWriter) {
        mic.onSamples = { [weak self] samples in
            guard let self else { return }
            try? writer.append(samples)
            self.localNoise.ingest(samples)
            self.onLevels?(samples.reduce(0) { max($0, abs($1)) }, -1)
            guard self.config.liveTranscription else { return }
            for chunk in self.localChunker.push(samples) {
                self.enqueueLive(chunk, channel: .local)
            }
        }
        mic.onHealth = { [weak self] health in
            guard let self else { return }
            switch health {
            case .ok: break
            case .restarted(let attempt): self.onHealth?(.micRestarted(attempt))
            case .lost(let reason): self.onHealth?(.micLost(reason))
            }
        }
    }

    private func wireTap(_ tap: ProcessTapRecorder, writer: StreamingWAVWriter) {
        tap.onSamples = { [weak self] samples in
            guard let self else { return }
            try? writer.append(samples)
            self.remoteNoise.ingest(samples)
            self.onLevels?(-1, samples.reduce(0) { max($0, abs($1)) })
            guard self.config.liveTranscription else { return }
            for chunk in self.remoteChunker.push(samples) {
                self.enqueueLive(chunk, channel: .remote)
            }
        }
        tap.onHealth = { [weak self] health in
            guard let self else { return }
            switch health {
            case .ok: break
            case .recalibrated(let from, let to): self.onHealth?(.tapRecalibrated(from: from, to: to))
            case .stalled: self.onHealth?(.tapStalled)
            case .driftDetected(let ratio): self.onHealth?(.tapDrift(ratio))
            }
        }
    }

    /// Replace a dead microphone recorder with a fresh one, feeding the same WAV
    /// writer. There is no restart entry point on MicrophoneRecorder itself: the old
    /// engine is abandoned (bounded by its own 3 s timeout) and a new one takes over.
    public func restartMicrophone() {
        guard config.captureMicrophone, let writer = localWriter else { return }
        micRecorder?.stop(timeout: 3)

        let mic = MicrophoneRecorder()
        wireMic(mic, writer: writer)
        micRecorder = mic
        do {
            try mic.start()
        } catch {
            log.error("microphone restart failed: \(error.localizedDescription, privacy: .public)")
            onHealth?(.micLost(error.localizedDescription))
        }
    }

    private func startGuardTimer() {
        let timer = DispatchSource.makeTimerSource(queue: guardQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.evaluateGuards() }
        timer.resume()
        guardTimer = timer
    }

    private func evaluateGuards() {
        guard state == .recording, let sessionGuards else { return }
        let elapsed = Date().timeIntervalSince(startDate)
        let localSilent = config.captureMicrophone ? !localNoise.isSpeech : true
        let remoteSilent = config.captureSystemAudio ? !remoteNoise.isSpeech : true
        let events = sessionGuards.evaluate(elapsedSeconds: elapsed, isSilent: localSilent && remoteSilent)
        for event in events {
            switch event {
            case .approachingMaxDuration(let minutesLeft):
                onNotice?("This recording will stop automatically in \(minutesLeft) min.")
            case .maxDurationReached:
                onAutoStopRequested?("Reached the recording time limit. Stopping and finishing up.")
            case .silence(let seconds):
                onHealth?(.silence(seconds: seconds))
            case .silenceTimeout:
                onAutoStopRequested?("No one has spoken for 30 minutes. Stopping and finishing up.")
            }
        }
    }

    private func enqueueLive(_ chunk: StreamingChunker.Chunk, channel: SpeakerChannel) {
        transcribeQueue.async { [weak self] in
            // Recording, obviously; also "Stopping…", because that is the state
            // performStop() sets BEFORE draining the tail chunks it just flushed —
            // without this the last few seconds of every meeting would be dropped.
            guard let self, self.state == .recording || self.state == .finalising("Stopping…") else { return }
            var options = WhisperEngine.Options.live
            options.language = self.languageForDecoding
            options.initialPrompt = self.initialPrompt
            do {
                let segments = try self.engine.transcribe(samples: chunk.samples,
                                                          options: options,
                                                          timeOffset: chunk.startTime)
                for var seg in segments {
                    seg.channel = channel
                    seg.speaker = channel == .local ? self.config.speakerNameForLocal : "Others"
                    self.stateLock.lock(); self.liveSegments.append(seg); self.stateLock.unlock()
                    self.onLiveSegment?(seg)
                }
            } catch {
                self.log.error("live chunk failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Finish

    /// The order in which stop() does its work, extracted so the order itself is
    /// unit-testable with plain closures standing in for the two recorders: no Core
    /// Audio, no AVAudioEngine, and closures that block prove the order still holds.
    struct StopSequencer {
        var stopTap: () -> Void
        var stopMic: () -> Void
        var closeWriters: () -> Void
        var drain: () -> Void

        func run() {
            // The tap first: stopping it never touches a Bluetooth profile. Stopping
            // the microphone first was the 2026-09-03 mechanism — releasing the
            // AirPods mic flips them from HFP to A2DP, which can block Core Audio
            // for a long time, and the tap kept writing at 2x while that blocked.
            stopTap()
            stopMic()
            // Writers closed before anything that can itself block further: the WAV
            // files are the meeting, everything after this is best-effort.
            closeWriters()
            drain()
        }
    }

    /// Stop capture and produce the final transcript.
    public func stop() throws -> Result {
        guard state == .recording else { throw AudioError.unsupported("not recording") }
        return try stopQueue.sync { try performStop() }
    }

    private func performStop() throws -> Result {
        guardTimer?.cancel(); guardTimer = nil
        setState(.finalising("Stopping…"))

        let stopStarted = Date()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.onHealth?(.stopTakingLong(seconds: Date().timeIntervalSince(stopStarted)))
            // Idempotent (the writers guard their own close with a lock): if capture
            // has not actually stopped yet, the meeting on disk is protected right
            // now rather than whenever the blocked call eventually returns.
            try? self.localWriter?.close()
            try? self.remoteWriter?.close()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: watchdog)
        defer { watchdog.cancel() }

        var remoteStopDate = Date()
        var localStopDate = Date()
        let localURL = localWriter?.url
        let remoteURL = remoteWriter?.url

        let sequencer = StopSequencer(
            stopTap: { [weak self] in
                guard let self else { return }
                do { try self.tapRecorder?.stop() } catch {
                    self.log.error("tap stop failed: \(error.localizedDescription, privacy: .public)")
                }
                remoteStopDate = Date()
            },
            stopMic: { [weak self] in
                guard let self else { return }
                self.micRecorder?.stop(timeout: 3)
                localStopDate = Date()
            },
            closeWriters: { [weak self] in
                guard let self else { return }
                try? self.localWriter?.close()
                try? self.remoteWriter?.close()
            },
            drain: { [weak self] in
                guard let self else { return }
                if self.config.liveTranscription {
                    if let c = self.localChunker.flush() { self.enqueueLive(c, channel: .local) }
                    if let c = self.remoteChunker.flush() { self.enqueueLive(c, channel: .remote) }
                }
                self.transcribeQueue.sync { }   // drain
            })
        sequencer.run()

        micRecorder = nil
        tapRecorder = nil
        localWriter = nil
        remoteWriter = nil

        let localWallClockSpan = localStopDate.timeIntervalSince(startDate)
        let remoteWallClockSpan = remoteStopDate.timeIntervalSince(startDate)

        var transcript = Transcript(title: config.title,
                                    startedAt: startDate,
                                    endedAt: Date(),
                                    model: engine.modelName,
                                    languageMode: config.languageMode,
                                    meetingURL: meetingURL)
        stateLock.lock(); transcript.segments = liveSegments; stateLock.unlock()
        transcript.participants = Array(Set(transcript.segments.map(\.speaker))).sorted()

        let basename = TranscriptExporter.basename(for: transcript)
        let draftBasename = "\(basename) (draft)"

        // Before anything that can take minutes: the draft. If the final pass is
        // slow, cancelled, or the process dies, this is the meeting. Deleted only
        // once the final files are written.
        let draftFormats: [TranscriptFormat] = [.markdown, .json]
        let draftURLs = (try? TranscriptExporter.writeAll(transcript, to: config.outputDirectory,
                                                           basename: draftBasename,
                                                           formats: draftFormats)) ?? []
        setState(.finalising("Draft saved"))

        func promoteDraftToFinal() -> Result {
            var kept: [URL] = []
            for draftURL in draftURLs {
                let finalName = draftURL.lastPathComponent.replacingOccurrences(of: " (draft)", with: "")
                let finalURL = config.outputDirectory.appendingPathComponent(finalName)
                try? FileManager.default.removeItem(at: finalURL)
                if (try? FileManager.default.moveItem(at: draftURL, to: finalURL)) != nil {
                    kept.append(finalURL)
                }
            }
            return finish(transcript: transcript, files: kept, localURL: localURL, remoteURL: remoteURL)
        }

        guard config.finalPass else {
            // Instant stop by design: the live segments are the whole deliverable,
            // so write every requested format, not just the draft pair.
            setState(.finalising("Writing files"))
            let files = try TranscriptExporter.writeAll(transcript, to: config.outputDirectory,
                                                        basename: basename, formats: config.formats)
            for draftURL in draftURLs { try? FileManager.default.removeItem(at: draftURL) }
            return finish(transcript: transcript, files: files, localURL: localURL, remoteURL: remoteURL)
        }

        stateLock.lock(); let alreadyCancelled = cancelFinalPassRequested; stateLock.unlock()
        if alreadyCancelled { return promoteDraftToFinal() }

        // The 2x-speed signature of 2026-09-03: a WAV whose audio duration is far
        // longer than the wall clock it was actually captured over. Transcribing
        // 13 h of doubled audio is exactly what never finished that night.
        var effectiveLocalURL = localURL
        var effectiveRemoteURL = remoteURL
        if let localURL, localWallClockSpan > 1,
           let dur = try? WAV.read(localURL).duration, dur > localWallClockSpan * 1.25 {
            effectiveLocalURL = nil
            onNotice?("This recording ran at the wrong speed. Run `kulak recover \(sessionStamp)` to rebuild it.")
        }
        if let remoteURL, remoteWallClockSpan > 1,
           let dur = try? WAV.read(remoteURL).duration, dur > remoteWallClockSpan * 1.25 {
            effectiveRemoteURL = nil
            onNotice?("This recording ran at the wrong speed. Run `kulak recover \(sessionStamp)` to rebuild it.")
        }

        let draftLocalSegments = transcript.segments.filter { $0.channel == .local }
        let draftRemoteSegments = transcript.segments.filter { $0.channel == .remote }

        do {
            var segments = try runFinalPass(localURL: effectiveLocalURL, remoteURL: effectiveRemoteURL)
            if effectiveLocalURL == nil, localURL != nil { segments += draftLocalSegments }
            if effectiveRemoteURL == nil, remoteURL != nil { segments += draftRemoteSegments }
            transcript.segments = segments.sorted { $0.start < $1.start }
        } catch {
            stateLock.lock(); let cancelled = cancelFinalPassRequested; stateLock.unlock()
            guard cancelled else { throw error }
            return promoteDraftToFinal()
        }

        transcript.participants = Array(Set(transcript.segments.map(\.speaker))).sorted()
        setState(.finalising("Writing files"))
        let files = try TranscriptExporter.writeAll(transcript, to: config.outputDirectory,
                                                    basename: basename, formats: config.formats)
        for draftURL in draftURLs { try? FileManager.default.removeItem(at: draftURL) }

        return finish(transcript: transcript, files: files, localURL: localURL, remoteURL: remoteURL)
    }

    private func finish(transcript: Transcript, files: [URL], localURL: URL?, remoteURL: URL?) -> Result {
        var keptLocal = localURL
        var keptRemote = remoteURL
        if config.deleteAudioWhenDone {
            if let localURL { try? FileManager.default.removeItem(at: localURL); keptLocal = nil }
            if let remoteURL { try? FileManager.default.removeItem(at: remoteURL); keptRemote = nil }
        }
        setState(.finished)
        return Result(transcript: transcript, files: files, localAudio: keptLocal, remoteAudio: keptRemote)
    }

    /// Give up on the accurate second pass and keep whatever draft is already on
    /// disk. Called by the "Keep the draft, skip the accurate pass" /
    /// "Keep the draft and finish later" button, from any thread.
    ///
    /// `engine.cancel()` alone is not quite enough to guarantee this lands: a plain
    /// (non-batch) `WhisperEngine.transcribe()` call resets its own cancel flag the
    /// moment it starts, so a cancel that arrives in the gap between two channels
    /// could otherwise be silently absorbed. `cancelFinalPassRequested` is this
    /// session's own flag, checked before each channel begins and in the catch
    /// around the final pass, so a cancel is never lost to that race.
    public func skipAccuratePass() {
        stateLock.lock(); cancelFinalPassRequested = true; stateLock.unlock()
        engine.cancel()
    }

    /// Cancel without producing anything. Audio files are left on disk.
    public func abandon() {
        guardTimer?.cancel(); guardTimer = nil
        try? tapRecorder?.stop()
        micRecorder?.stop(timeout: 3)
        micRecorder = nil
        tapRecorder = nil
        engine.cancel()
        try? localWriter?.close()
        try? remoteWriter?.close()
        localWriter = nil
        remoteWriter = nil
        setState(.idle)
    }

    // MARK: - Final pass

    private struct FinalPassCancelled: Error {}

    private func checkFinalPassCancellation() throws {
        stateLock.lock(); let cancelled = cancelFinalPassRequested; stateLock.unlock()
        if cancelled { throw FinalPassCancelled() }
    }

    /// On "auto", cut the recording on silence and decide the language per chunk.
    /// A single whisper_full call picks ONE language for the whole file, which loses
    /// most of a meeting that switches between Turkish, German and English.
    /// With a language pinned there is nothing to decide, so the plain path is used.
    private func transcribeRespectingLanguageMode(
        _ samples: [Float],
        options: WhisperEngine.Options,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> [TranscriptSegment] {
        if config.languageMode == "auto" {
            return try engine.transcribeMixedLanguage(samples: samples,
                                                      options: options,
                                                      vadModelPath: vadModelPath,
                                                      progress: progress)
        }
        return try engine.transcribe(samples: samples, options: options, progress: progress)
    }

    private func runFinalPass(localURL: URL?, remoteURL: URL?) throws -> [TranscriptSegment] {
        var all: [TranscriptSegment] = []

        var options = WhisperEngine.Options.archival
        options.language = languageForDecoding
        options.initialPrompt = initialPrompt
        options.vadModelPath = vadModelPath
        options.useVAD = vadModelPath != nil

        // Two passes, weighted for the progress bar by how much audio each holds.
        let localDuration = localURL.flatMap { (try? WAV.read($0))?.duration } ?? 0
        let remoteDuration = remoteURL.flatMap { (try? WAV.read($0))?.duration } ?? 0
        let total = max(0.001, localDuration + remoteDuration)

        try checkFinalPassCancellation()
        if let localURL, localDuration > 0.5 {
            setState(.finalising("Transcribing your audio"))
            let audio = try WAV.read(localURL)
            let weight = localDuration / total
            let segs = try transcribeRespectingLanguageMode(audio.samples, options: options) { [weak self] p in
                self?.onFinalProgress?(p * weight, "Transcribing your audio")
            }
            all += segs.map { seg in
                var s = seg
                s.channel = .local
                s.speaker = config.speakerNameForLocal
                return s
            }
        }

        try checkFinalPassCancellation()
        if let remoteURL, remoteDuration > 0.5 {
            setState(.finalising("Transcribing the other participants"))
            let audio = try WAV.read(remoteURL)
            let base = localDuration / total
            let weight = remoteDuration / total
            var segs = try transcribeRespectingLanguageMode(audio.samples, options: options) { [weak self] p in
                self?.onFinalProgress?(base + p * weight, "Transcribing the other participants")
            }

            if config.diarizeRemote, segs.count > 1 {
                setState(.finalising("Separating speakers"))
                segs = SpeakerDiarizer.assignSpeakers(to: segs, audio: audio.samples, sampleRate: audio.sampleRate)
            } else {
                segs = segs.map { var s = $0; s.speaker = "Others"; return s }
            }
            all += segs.map { seg in
                var s = seg
                s.channel = .remote
                if s.speaker.isEmpty { s.speaker = "Others" }
                return s
            }
        }

        return all.sorted { $0.start < $1.start }
    }
}

extension ISO8601DateFormatter {
    /// Sortable, filesystem-safe, and readable at a glance: 2026-08-20-1830.
    static let filenameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
