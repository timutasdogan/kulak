import Foundation
import SwiftUI
import Combine
import KulakCore
import AVFoundation

/// Thin UserDefaults accessors with explicit defaults, so a missing key never
/// silently becomes false or an empty string.
enum Defaults {
    static func string(_ key: String, _ fallback: String) -> String {
        UserDefaults.standard.object(forKey: key) as? String ?? fallback
    }
    static func bool(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
    static func set(_ key: String, _ value: Any) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

/// Everything the menu bar UI observes. One object, because the app is small and a
/// meeting recorder has genuinely global state: you are either recording or you are not.
@MainActor
final class AppState: ObservableObject {

    enum Phase: Equatable {
        case idle
        case armed              // a meeting was detected, waiting for the user or auto-start
        case recording
        case finalising(String, Double)
        case done(String)
        case error(String)
    }

    // MARK: - Published state

    @Published var phase: Phase = .idle
    @Published var liveSegments: [TranscriptSegment] = []
    @Published var detectedMeeting: MeetDetector.Meeting?
    @Published var elapsed: TimeInterval = 0
    @Published var localLevel: Float = 0
    @Published var remoteLevel: Float = 0
    @Published var lastResult: RecordingSession.Result?
    @Published var statusMessage: String = "Ready"

    // MARK: - Health, added 2026-09-04 so nothing about capture ever fails silently
    // again the way it did on 2026-09-03 (the runaway recording).

    /// Seconds of audio actually written to disk, refreshed alongside `elapsed`.
    /// Compared against wall-clock `elapsed` this is what would have exposed the
    /// runaway while it was still happening instead of 4.4 h later.
    @Published var capturedSeconds: TimeInterval = 0
    /// Free-text health notices, most recent last. Shown as a small rolling list;
    /// not the dedicated Notices below, which need their own buttons.
    @Published var healthNotices: [String] = []
    /// Set while the microphone is known to be dead, cleared on reconnect or restart.
    @Published var micLostReason: String?
    @Published var micLostAt: Date?
    /// True once stopping has taken more than 10 s. The recording is already safe
    /// on disk; this only changes what the UI offers.
    @Published var stopTakingLong = false
    /// "No one has spoken for N minutes." Cleared when the recording ends.
    @Published var silenceNotice: String?
    /// The meeting's browser tab or audio activity ended while still recording and
    /// autoStart is off, so nothing is stopping the recording on its own.
    @Published var meetingEndedNotice = false
    /// "about 12 min left", derived from progress over the last 30 s. Nil until
    /// there is enough history to say anything honest.
    @Published var etaText: String?

    // Permissions, surfaced so the UI can nag once and then stop.
    @Published var microphoneGranted = false
    @Published var systemAudioWorks = true
    /// Set when the permission check could not reach a verdict, for diagnostics only.
    @Published var systemAudioNote: String?
    /// Whether any browser that could host a meeting is running. Not an error.
    @Published var meetingHostRunning = false
    @Published var automationGranted = false

    // MARK: - Settings (persisted)
    //
    // Deliberately @Published backed by UserDefaults rather than @AppStorage.
    // @AppStorage is a View property wrapper: inside an ObservableObject it stores
    // the value but never fires objectWillChange, so the UI silently stops updating.

    @Published var languageMode: String = Defaults.string("languageMode", "auto") {
        didSet { Defaults.set("languageMode", languageMode) }
    }
    @Published var modelID: String = Defaults.string("modelID", ModelCatalog.recommended.id) {
        didSet { Defaults.set("modelID", modelID) }
    }
    @Published var autoStart: Bool = Defaults.bool("autoStart", false) {
        didSet { Defaults.set("autoStart", autoStart) }
    }
    @Published var captureMicrophone: Bool = Defaults.bool("captureMicrophone", true) {
        didSet { Defaults.set("captureMicrophone", captureMicrophone) }
    }
    @Published var captureSystemAudio: Bool = Defaults.bool("captureSystemAudio", true) {
        didSet { Defaults.set("captureSystemAudio", captureSystemAudio) }
    }
    @Published var liveTranscription: Bool = Defaults.bool("liveTranscription", true) {
        didSet { Defaults.set("liveTranscription", liveTranscription) }
    }
    @Published var finalPass: Bool = Defaults.bool("finalPass", true) {
        didSet { Defaults.set("finalPass", finalPass) }
    }
    @Published var diarizeRemote: Bool = Defaults.bool("diarizeRemote", true) {
        didSet { Defaults.set("diarizeRemote", diarizeRemote) }
    }
    @Published var deleteAudioWhenDone: Bool = Defaults.bool("deleteAudioWhenDone", false) {
        didSet { Defaults.set("deleteAudioWhenDone", deleteAudioWhenDone) }
    }
    @Published var speakerName: String = Defaults.string("speakerName", "Me") {
        didSet { Defaults.set("speakerName", speakerName) }
    }
    @Published var vocabulary: String = Defaults.string("vocabulary", "") {
        didSet { Defaults.set("vocabulary", vocabulary) }
    }
    @Published var outputPath: String = Defaults.string("outputPath", "") {
        didSet { Defaults.set("outputPath", outputPath) }
    }

    var outputDirectory: URL {
        if !outputPath.isEmpty { return URL(fileURLWithPath: outputPath) }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Kulak", isDirectory: true)
    }

    // MARK: - Internals

    let models = ModelManager.shared
    private var engine: WhisperEngine?
    private var session: RecordingSession?
    private let detector = MeetDetector()
    private var timer: Timer?
    private var startedAt: Date?
    /// (timestamp, progress) samples from the last 30 s, for the final-pass ETA.
    private var progressSamples: [(Date, Double)] = []

    @Published var modelLoading = false
    @Published var installedModels: [ModelDescriptor] = []
    @Published var downloadProgress: [String: Double] = [:]

    var isRecording: Bool { if case .recording = phase { return true }; return false }
    var isBusy: Bool {
        switch phase {
        case .recording, .finalising: return true
        default: return false
        }
    }

    init() {
        WhisperEngine.silenceLibraryLogging()
        refreshModels()
        refreshPermissions()

        detector.onSignal = { [weak self] signal in
            Task { @MainActor in self?.handle(signal) }
        }
        detector.start()

        NotificationCenter.default.addObserver(forName: .kulakWillTerminate,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareForTermination() }
        }
    }

    // MARK: - Permissions

    func refreshPermissions() {
        microphoneGranted = MicrophoneRecorder.authorizationStatus == .authorized
        automationGranted = AppleEventsPermission.status == .granted
    }

    func requestMicrophone() {
        Task {
            let granted = await MicrophoneRecorder.requestAccess()
            await MainActor.run { self.microphoneGranted = granted }
        }
    }

    /// Ask whether system audio capture is permitted, without requiring anything to
    /// be playing. The previous version started a tap and counted frames, which
    /// reported failure during any quiet moment and told the user to grant a
    /// permission they had already granted.
    func testSystemAudio() {
        if ProcessInfo.processInfo.environment["KULAK_SKIP_AUDIO_PROBE"] != nil { return }
        Task.detached { [weak self] in
            let permission = ProcessTapRecorder.systemAudioPermission()
            let browserRunning = ProcessTapRecorder.meetingHostIsRunning()
            NSLog("[kulak] system audio permission = \(permission); browser running = \(browserRunning)")
            await MainActor.run {
                guard let self else { return }
                switch permission {
                case .granted:
                    self.systemAudioWorks = true
                    self.systemAudioNote = nil
                case .denied:
                    self.systemAudioWorks = false
                    self.systemAudioNote = nil
                case .undetermined(let reason):
                    // Do not nag on an inconclusive result; fail loudly at record time
                    // instead of crying wolf here.
                    self.systemAudioWorks = true
                    self.systemAudioNote = reason
                }
                self.meetingHostRunning = browserRunning
            }
        }
    }

    func openPrivacySettings(_ pane: String) {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - Models

    func refreshModels() {
        installedModels = models.installedTranscribers
        if models.resolveTranscriber(preferred: modelID) == nil {
            statusMessage = "No model installed"
        }
    }

    func download(_ descriptor: ModelDescriptor) {
        downloadProgress[descriptor.id] = 0
        _ = models.download(descriptor) { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .progress(let p, _, _):
                    self.downloadProgress[descriptor.id] = p
                case .finished:
                    self.downloadProgress.removeValue(forKey: descriptor.id)
                    self.refreshModels()
                    self.statusMessage = "\(descriptor.displayName) ready"
                case .failed(let message):
                    self.downloadProgress.removeValue(forKey: descriptor.id)
                    self.phase = .error(message)
                }
            }
        }
    }

    private func loadEngineIfNeeded() throws -> WhisperEngine {
        if let engine, engine.modelName == models.resolveTranscriber(preferred: modelID)?.fileName {
            return engine
        }
        guard let descriptor = models.resolveTranscriber(preferred: modelID) else {
            throw WhisperEngine.EngineError.modelNotFound("no model installed")
        }
        let fresh = try WhisperEngine(modelPath: models.url(for: descriptor).path, useGPU: true)
        engine = fresh
        return fresh
    }

    // MARK: - Meeting detection

    private func handle(_ signal: MeetDetector.Signal) {
        switch signal {
        case .started(let meeting):
            detectedMeeting = meeting
            guard !isBusy else { return }
            if autoStart {
                start(title: meeting.displayTitle, url: meeting.url, trigger: .automatic)
            } else {
                phase = .armed
                statusMessage = "Meeting detected: \(meeting.displayTitle)"
            }
        case .ended:
            detectedMeeting = nil
            if case .armed = phase { phase = .idle; statusMessage = "Ready" }
            if isRecording {
                if autoStart {
                    stop()
                } else {
                    // Nothing else is going to stop this recording: say so and let
                    // the user decide, rather than silently keep it running.
                    meetingEndedNotice = true
                }
            }
        }
    }

    // MARK: - Recording

    /// Why a recording is beginning. Every start has to say, and an automatic start
    /// is refused unless the user actually enabled that.
    ///
    /// This exists because a recording once began without anyone pressing anything.
    /// The cause was never reproduced, so rather than explain it away the invariant is
    /// enforced at the only entry point: a meeting recorder must not start itself.
    enum StartTrigger { case user, automatic }

    func start(title: String? = nil, url: String? = nil, trigger: StartTrigger = .user) {
        if trigger == .automatic && !autoStart {
            NSLog("[kulak] refused an automatic start: autoStart is off")
            return
        }
        NSLog("[kulak] start(trigger: \(trigger)) autoStart=\(autoStart)")
        guard !isBusy else { return }
        liveSegments.removeAll()
        lastResult = nil
        elapsed = 0
        capturedSeconds = 0
        healthNotices.removeAll()
        micLostReason = nil
        micLostAt = nil
        stopTakingLong = false
        silenceNotice = nil
        meetingEndedNotice = false
        etaText = nil
        progressSamples.removeAll()

        do {
            let engine = try loadEngineIfNeeded()
            var config = RecordingSession.Configuration(
                title: title ?? detectedMeeting?.displayTitle ?? "Meeting",
                outputDirectory: outputDirectory)
            config.languageMode = languageMode
            config.captureMicrophone = captureMicrophone
            config.captureSystemAudio = captureSystemAudio
            config.liveTranscription = liveTranscription
            config.finalPass = finalPass
            config.diarizeRemote = diarizeRemote
            config.deleteAudioWhenDone = deleteAudioWhenDone
            config.speakerNameForLocal = speakerName.isEmpty ? "Me" : speakerName
            config.vocabulary = vocabulary
                .components(separatedBy: CharacterSet(charactersIn: ",\n"))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            let s = RecordingSession(configuration: config, engine: engine, vadModelPath: models.vadPath())
            s.meetingURL = url ?? detectedMeeting?.url
            s.onLiveSegment = { [weak self] segment in
                Task { @MainActor in
                    self?.liveSegments.append(segment)
                    if let count = self?.liveSegments.count, count > 400 {
                        self?.liveSegments.removeFirst(count - 400)
                    }
                }
            }
            s.onFinalProgress = { [weak self] progress, stage in
                Task { @MainActor in
                    self?.phase = .finalising(stage, progress)
                    self?.recordProgressSample(progress)
                }
            }
            s.onLevels = { [weak self] local, remote in
                Task { @MainActor in
                    if local >= 0 { self?.localLevel = local }
                    if remote >= 0 { self?.remoteLevel = remote }
                }
            }
            s.onHealth = { [weak self] health in
                Task { @MainActor in self?.handle(health) }
            }
            s.onNotice = { [weak self] message in
                Task { @MainActor in self?.appendHealthNotice(message) }
            }
            s.onAutoStopRequested = { [weak self] reason in
                Task { @MainActor in
                    self?.statusMessage = reason
                    self?.stop()
                }
            }

            try s.start()
            session = s
            startedAt = Date()
            phase = .recording
            statusMessage = "Recording"
            startTicking()
        } catch {
            phase = .error(error.localizedDescription)
            statusMessage = error.localizedDescription
        }
    }

    func stop() {
        guard isRecording, let s = session else { return }
        // The elapsed clock keeps ticking through the whole stop sequence — it used
        // to freeze the instant Stop was clicked, which is exactly what hid the
        // 2026-09-03 runaway: a frozen "2:07:00" instead of a clock plainly running
        // away to "4:32:10". It only stops once the outcome (done or error) is known.
        phase = .finalising("Stopping…", 0)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try s.stop()
                await MainActor.run {
                    self?.stopTicking()
                    self?.lastResult = result
                    self?.session = nil
                    let name = result.files.first?.deletingPathExtension().lastPathComponent ?? "transcript"
                    self?.phase = .done(name)
                    self?.statusMessage = "Saved \(result.transcript.segments.count) segments"
                    self?.stopTakingLong = false
                    self?.silenceNotice = nil
                    self?.meetingEndedNotice = false
                    self?.micLostReason = nil
                    self?.micLostAt = nil
                    self?.etaText = nil
                }
            } catch {
                await MainActor.run {
                    self?.stopTicking()
                    self?.session = nil
                    self?.phase = .error(error.localizedDescription)
                    self?.statusMessage = error.localizedDescription
                    self?.stopTakingLong = false
                    self?.silenceNotice = nil
                    self?.meetingEndedNotice = false
                    self?.micLostReason = nil
                    self?.micLostAt = nil
                    self?.etaText = nil
                }
            }
        }
    }

    /// Give up on the accurate second pass; whatever draft is already on disk
    /// becomes the transcript. Bound to the "Keep the draft, skip the accurate
    /// pass" / "Keep the draft and finish later" button.
    func skipAccuratePass() {
        session?.skipAccuratePass()
    }

    func restartMicrophone() {
        session?.restartMicrophone()
        micLostReason = nil
        micLostAt = nil
    }

    func cancel() {
        stopTicking()
        session?.abandon()
        session = nil
        phase = .idle
        statusMessage = "Cancelled"
        stopTakingLong = false
        silenceNotice = nil
        meetingEndedNotice = false
        micLostReason = nil
        micLostAt = nil
        healthNotices.removeAll()
        etaText = nil
    }

    // MARK: - Health

    private func handle(_ health: SessionHealth) {
        switch health {
        case .micLost(let reason):
            micLostReason = reason
            micLostAt = Date()
            appendHealthNotice("Microphone lost: \(reason)")
        case .micRestarted(let attempt):
            micLostReason = nil
            micLostAt = nil
            appendHealthNotice("Microphone reconnected (attempt \(attempt)).")
        case .tapRecalibrated(let from, let to):
            appendHealthNotice("Meeting audio rate changed from \(Int(from)) Hz to \(Int(to)) Hz; recalibrated.")
        case .tapStalled:
            appendHealthNotice("Meeting audio has stalled.")
        case .tapDrift(let ratio):
            appendHealthNotice(String(format: "Meeting audio is running at %.1fx speed.", ratio))
        case .silence(let seconds):
            silenceNotice = "No one has spoken for \(max(1, Int(seconds / 60))) minutes."
        case .stopTakingLong:
            stopTakingLong = true
            appendHealthNotice("Audio device is not responding. Your recording is safe on disk.")
        }
    }

    private func appendHealthNotice(_ message: String) {
        healthNotices.append(message)
        if healthNotices.count > 5 { healthNotices.removeFirst(healthNotices.count - 5) }
    }

    /// Feeds the final-pass ETA: keeps only the last 30 s of (time, progress)
    /// samples and estimates the remaining time from how fast progress moved
    /// across that window, so a stalled pass honestly shows no ETA rather than a
    /// stale one.
    private func recordProgressSample(_ progress: Double) {
        let now = Date()
        progressSamples.append((now, progress))
        progressSamples.removeAll { now.timeIntervalSince($0.0) > 30 }
        guard let first = progressSamples.first, progressSamples.count >= 2 else {
            etaText = nil
            return
        }
        let dt = now.timeIntervalSince(first.0)
        let dp = progress - first.1
        guard dt > 1, dp > 0.001 else {
            etaText = nil
            return
        }
        let remaining = (1 - progress) * dt / dp
        guard remaining.isFinite, remaining > 0 else {
            etaText = nil
            return
        }
        let minutes = max(1, Int((remaining / 60).rounded()))
        etaText = "about \(minutes) min left"
    }

    /// Release the Whisper context before the process exits.
    ///
    /// ggml frees its Metal device from a static destructor, which asserts if a
    /// context still holds residency sets. Dropping the engine first turns a crash
    /// on quit into a clean exit.
    func prepareForTermination() {
        if isRecording { session?.abandon() }
        session = nil
        engine = nil
        detector.stop()
    }

    func revealLastTranscript() {
        guard let file = lastResult?.files.first else {
            NSWorkspace.shared.open(outputDirectory)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    // MARK: - Timer

    private func startTicking() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.startedAt else { return }
                self.elapsed = Date().timeIntervalSince(start)
                // Only while actually recording: once stop() begins the writers are
                // closed and dropped in short order, and capturedSeconds should hold
                // at "how much was captured", not fall back to 0 while elapsed keeps
                // climbing through the stop sequence.
                if self.isRecording {
                    self.capturedSeconds = self.session?.capturedSeconds ?? self.capturedSeconds
                }
            }
        }
    }

    private func stopTicking() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Display helpers

    var menuBarSymbol: String {
        switch phase {
        case .recording: return "waveform.circle.fill"
        case .finalising: return "hourglass"
        case .armed: return "waveform.badge.plus"
        case .error: return "exclamationmark.triangle"
        default: return "waveform"
        }
    }

    var elapsedText: String { Self.clockText(elapsed) }

    /// "Captured 2:07 of 6:32 · microphone lost at 20:41", the line that would have
    /// caught the 2026-09-03 runaway while it was still happening: shown whenever
    /// what actually landed on disk has drifted more than a minute from wall clock,
    /// during recording as much as during stopping. Nil the rest of the time.
    var captureMismatchLine: String? {
        guard isRecording || isBusy else { return nil }
        guard abs(capturedSeconds - elapsed) > 60 else { return nil }
        var line = "Captured \(Self.clockText(capturedSeconds)) of \(Self.clockText(elapsed))"
        if let at = micLostAt {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            line += " · microphone lost at \(f.string(from: at))"
        }
        return line
    }

    private static func clockText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
