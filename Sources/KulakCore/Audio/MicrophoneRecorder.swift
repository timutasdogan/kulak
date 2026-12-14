import Foundation
import AVFoundation
import OSLog

/// What the microphone capture is doing, for the UI and the session log.
///
/// Consumed by RecordingSession; the point of it is that no microphone failure is
/// ever silent again. On 2026-09-03 the engine died at 20:41:47 and nothing said so.
public enum MicHealth: Sendable, Equatable {
    case ok
    case restarted(attempt: Int)
    case lost(String)
}

/// Captures the local microphone and delivers 16 kHz mono float frames.
///
/// Kept separate from the process tap on purpose: because the near end and the far
/// end arrive as two independent streams, "who is speaking" is already answered for
/// the user's own speech without any diarization guesswork.
///
/// The recorder survives input-route changes. AVAudioEngine's aggregate device is
/// destroyed whenever the default input moves (AirPods to built-in, HFP 24 kHz to
/// A2DP 48 kHz, built-in at 96 kHz), and the old engine never recovers on its own.
/// Two things catch that: the AVAudioEngineConfigurationChange notification, and a
/// watchdog for route flaps that post no notification at all. Both lead to the same
/// place: throw the engine away, build a new one, read the format again, restart.
public final class MicrophoneRecorder: @unchecked Sendable {

    private let log = Logger(subsystem: "com.timu.kulak", category: "Microphone")
    private let targetSampleRate: Double

    /// Every call that can block inside Core Audio runs here: teardown, rebuild and
    /// the stop sequence. Apple is explicit that the engine must not be torn down
    /// from inside the configuration-change notification, and a Bluetooth device
    /// being rebuilt can hold `engine.stop()` for minutes. Nothing on the caller's
    /// thread ever waits on this queue without a timeout.
    private let queue = DispatchQueue(label: "com.timu.kulak.microphone", qos: .userInitiated)
    private let lock = NSLock()

    // Everything below is guarded by `lock`.
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var installedFormat: MicRestartPolicy.StreamFormat?
    private var watchdog: DispatchSourceTimer?
    private var _isRunning = false
    private var stopRequested = false
    private var _framesDelivered = 0
    private var _lastPeak: Float = 0
    private var _restartCount = 0
    private var lastBufferAt = Date.distantPast
    /// When the engine currently installed was started. Every engine posts a
    /// configuration change of its own while it comes up, so this is what the flap
    /// window is measured against, not just restarts.
    private var lastEngineStartAt: Date?

    /// Called on a background thread with 16 kHz mono float frames.
    public var onSamples: (@Sendable ([Float]) -> Void)?
    /// Capture health. Fires on start, on every recovered route change, and once if
    /// the microphone is gone for good. `.ok` arrives on the thread that called
    /// `start()`; everything after that arrives on the recorder's private queue.
    public var onHealth: (@Sendable (MicHealth) -> Void)?
    /// Backoff, watchdog and flap rules. Set it before `start()`.
    public var restartPolicy = MicRestartPolicy()

    /// True only while frames can actually flow. It goes false the moment the engine
    /// is given up on, which is the signal that was missing before.
    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return _isRunning }
    /// Total 16 kHz frames handed to `onSamples` since `start()`, across restarts.
    public var framesDelivered: Int { lock.lock(); defer { lock.unlock() }; return _framesDelivered }
    /// Seconds of audio actually captured. Compare it with wall clock to see a gap.
    public var capturedSeconds: Double { Double(framesDelivered) / targetSampleRate }
    /// Running peak of the input signal, for the level meter in the UI.
    public var lastPeak: Float { lock.lock(); defer { lock.unlock() }; return _lastPeak }
    /// How many times the engine had to be rebuilt during this recording.
    public var restartCount: Int { lock.lock(); defer { lock.unlock() }; return _restartCount }

    public init(targetSampleRate: Double = 16_000) {
        self.targetSampleRate = targetSampleRate
    }

    deinit { stop() }

    /// Ask for microphone access. Returns the resolved grant.
    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    // MARK: - Start

    public func start() throws {
        lock.lock()
        if _isRunning { lock.unlock(); return }
        stopRequested = false
        _framesDelivered = 0
        _restartCount = 0
        lastEngineStartAt = nil
        lastBufferAt = Date()
        // Set before the engine exists: a route change during the first half second
        // is real, and a handler that found `isRunning` false would drop it.
        _isRunning = true
        lock.unlock()

        // The first attempt throws to the caller: if there is no input device at all
        // the recording should fail loudly instead of retrying in the background.
        do {
            try buildAndStartEngine()
        } catch {
            lock.lock(); _isRunning = false; lock.unlock()
            throw error
        }

        lock.lock()
        lastBufferAt = Date()
        lock.unlock()

        startWatchdog()
        onHealth?(.ok)
    }

    /// Build a brand new engine, install the tap and start it.
    ///
    /// Always a NEW AVAudioEngine: an engine whose aggregate device died cannot be
    /// restarted, and Apple's own guidance is not to reuse it from the configuration
    /// change path. The format is read immediately before `installTap`, never cached,
    /// because a format that no longer matches the hardware raises an Objective-C
    /// exception that Swift cannot catch.
    private func buildAndStartEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioError.unsupported("microphone reported a zero-channel or zero-rate format; is an input device selected?")
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: targetSampleRate,
                                         channels: 1,
                                         interleaved: false) else {
            throw AudioError.unsupported("could not build the 16 kHz mono target format")
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw AudioError.unsupported("could not convert \(Int(inputFormat.sampleRate)) Hz / \(inputFormat.channelCount) ch microphone audio to 16 kHz mono")
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        log.info("mic format: \(inputFormat.sampleRate, privacy: .public) Hz, \(inputFormat.channelCount, privacy: .public) ch")

        // The converter travels with the tap that created it, so a buffer from an
        // old engine can never be pushed through a converter built for a new format.
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer, converter: converter, targetFormat: target)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }

        let token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            // Never do the work here: this notification arrives on a Core Audio
            // thread and deallocating the engine from inside it is undefined.
            self?.queue.async { self?.recover(trigger: .configurationChange) }
        }

        lock.lock()
        self.engine = engine
        self.observer = token
        self.installedFormat = MicRestartPolicy.StreamFormat(sampleRate: inputFormat.sampleRate,
                                                             channelCount: Int(inputFormat.channelCount))
        self.lastBufferAt = Date()
        self.lastEngineStartAt = Date()
        lock.unlock()
    }

    // MARK: - Recovery

    private enum RestartTrigger { case configurationChange, watchdog }

    /// Runs on `queue`, so teardown, backoff and rebuild are serialised against each
    /// other and against `stop()`.
    private func recover(trigger: RestartTrigger) {
        lock.lock()
        let running = _isRunning
        let stopping = stopRequested
        let old = installedFormat
        let current = engine
        let sinceStart = lastEngineStartAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let idle = Date().timeIntervalSince(lastBufferAt)
        lock.unlock()
        guard running, !stopping else { return }
        // No engine installed yet means start() is still building one on another
        // thread. Recovering now would leave two engines on the same microphone.
        guard let current else { return }

        switch trigger {
        case .configurationChange:
            let now = currentInputFormat(of: current)
            guard restartPolicy.isRealChange(from: old, to: now, secondsSinceLastRestart: sinceStart) else {
                log.info("audio configuration change ignored: still \(now.sampleRate, privacy: .public) Hz, \(now.channelCount, privacy: .public) ch, \(sinceStart, format: .fixed(precision: 2), privacy: .public) s after this engine started")
                return
            }
            log.notice("audio configuration changed: \(old?.sampleRate ?? 0, privacy: .public) Hz/\(old?.channelCount ?? 0, privacy: .public) ch → \(now.sampleRate, privacy: .public) Hz/\(now.channelCount, privacy: .public) ch")

            // Wait out the first backoff step before throwing anything away. If the
            // engine comes through the change alive, the recording loses nothing;
            // rebuilding for no reason costs audio and, with AirPods, sets off
            // another HFP/A2DP flip and another change.
            guard sleepUnlessStopping(restartPolicy.delay(forAttempt: 1) ?? 0) else { return }
            if engineSurvivedTheChange(comparedWith: old) {
                log.notice("the microphone engine came through the configuration change; no rebuild")
                return
            }
            log.notice("rebuilding the microphone engine")
            restart(firstDelayAlreadyWaited: true)

        case .watchdog:
            log.error("no microphone buffers for \(idle, format: .fixed(precision: 1), privacy: .public) s; treating it as a route change and rebuilding the engine")
            restart(firstDelayAlreadyWaited: false)
        }
    }

    /// What the input node says right now. Zeroes when the device underneath died.
    private func currentInputFormat(of engine: AVAudioEngine?) -> MicRestartPolicy.StreamFormat {
        guard let engine else { return MicRestartPolicy.StreamFormat(sampleRate: 0, channelCount: 0) }
        let format = engine.inputNode.inputFormat(forBus: 0)
        return MicRestartPolicy.StreamFormat(sampleRate: format.sampleRate,
                                             channelCount: Int(format.channelCount))
    }

    /// Audio still arriving at the format the tap was installed with.
    private func engineSurvivedTheChange(comparedWith installed: MicRestartPolicy.StreamFormat?) -> Bool {
        lock.lock()
        let idle = Date().timeIntervalSince(lastBufferAt)
        let current = engine
        lock.unlock()
        guard let installed, current != nil else { return false }
        let unchanged = restartPolicy.isSameFormat(installed, currentInputFormat(of: current))
        return restartPolicy.engineSurvivedChange(secondsSinceLastBuffer: idle, formatUnchanged: unchanged)
    }

    /// Tear the old engine down completely, then rebuild with backoff until one
    /// attempt sticks or the policy gives up.
    private func restart(firstDelayAlreadyWaited: Bool) {
        teardownEngine()

        var lastError: String?
        var attempt = 1
        while let delay = restartPolicy.delay(forAttempt: attempt) {
            if !(attempt == 1 && firstDelayAlreadyWaited) {
                guard sleepUnlessStopping(delay) else { return }
            }
            do {
                try buildAndStartEngine()
                lock.lock()
                _restartCount += 1
                lastBufferAt = Date()
                let count = _restartCount
                lock.unlock()
                log.notice("microphone restarted on attempt \(attempt, privacy: .public) (restart \(count, privacy: .public) this recording)")
                onHealth?(.restarted(attempt: attempt))
                return
            } catch {
                lastError = error.localizedDescription
                log.error("microphone restart attempt \(attempt, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                teardownEngine()
            }
            attempt += 1
        }

        let reason = restartPolicy.lostReason(attempts: restartPolicy.maxAttempts, lastError: lastError)
        lock.lock()
        _isRunning = false
        let timer = watchdog
        watchdog = nil
        lock.unlock()
        timer?.cancel()
        log.error("microphone lost: \(reason, privacy: .public)")
        onHealth?(.lost(reason))
    }

    /// Drop the engine entirely: observer off, tap removed, engine stopped, reference
    /// released. Called on `queue` only, because both calls can block in Core Audio.
    private func teardownEngine() {
        lock.lock()
        let dying = engine
        engine = nil
        let token = observer
        observer = nil
        installedFormat = nil
        lock.unlock()

        if let token { NotificationCenter.default.removeObserver(token) }
        guard let dying else { return }
        dying.inputNode.removeTap(onBus: 0)
        dying.stop()
    }

    /// Sleep in slices so a `stop()` during the backoff is honoured within 50 ms
    /// instead of after the full 8 s. False means: stop was requested, give up.
    private func sleepUnlessStopping(_ delay: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(delay)
        while true {
            lock.lock(); let stopping = stopRequested || !_isRunning; lock.unlock()
            if stopping { return false }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return true }
            Thread.sleep(forTimeInterval: min(0.05, left))
        }
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.watchdogFired() }
        lock.lock()
        watchdog?.cancel()
        watchdog = timer
        lock.unlock()
        timer.resume()
    }

    private func watchdogFired() {
        lock.lock()
        let running = _isRunning
        let stopping = stopRequested
        let idle = Date().timeIntervalSince(lastBufferAt)
        lock.unlock()
        guard running, !stopping, restartPolicy.isStalled(secondsSinceLastBuffer: idle) else { return }
        recover(trigger: .watchdog)
    }

    // MARK: - Stop

    /// Stop capture, waiting at most 3 s for Core Audio to let go.
    public func stop() { stop(timeout: 3) }

    /// Stop capture and wait at most `timeout` for `removeTap` and `engine.stop()`.
    ///
    /// Those two calls can block for minutes inside the HAL while a Bluetooth device
    /// is rebuilt: releasing the AirPods microphone flips them from HFP to A2DP. On
    /// 2026-09-03 that blocked the whole stop sequence for 4.4 hours while the tap
    /// kept writing. So on timeout the engine object is simply abandoned: the
    /// reference is dropped, the blocked call finishes on the private queue whenever
    /// Core Audio feels like it, and the caller gets on with closing the files.
    public func stop(timeout: TimeInterval) {
        lock.lock()
        if !_isRunning, engine == nil, watchdog == nil, !stopRequested {
            lock.unlock()
            return
        }
        stopRequested = true
        _isRunning = false
        let dying = engine
        engine = nil
        let token = observer
        observer = nil
        let timer = watchdog
        watchdog = nil
        installedFormat = nil
        lock.unlock()

        timer?.cancel()
        if let token { NotificationCenter.default.removeObserver(token) }
        guard let dying else { return }

        let finished = DispatchSemaphore(value: 0)
        // `dying` is captured by this block, so if the wait below times out the
        // engine stays alive here and dies on this queue instead of on the caller's
        // thread. That is the whole point of abandoning it.
        queue.async {
            dying.inputNode.removeTap(onBus: 0)
            dying.stop()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            log.error("microphone stop timed out after \(Int(timeout.rounded()), privacy: .public) s; abandoning the engine")
        }
    }

    // MARK: - Capture

    private func handle(_ buffer: AVAudioPCMBuffer,
                        converter: AVAudioConverter,
                        targetFormat: AVAudioFormat) {
        lock.lock()
        let running = _isRunning
        if running { lastBufferAt = Date() }
        lock.unlock()
        // A tap belonging to an abandoned engine can still fire once or twice. Its
        // audio is not part of the recording any more.
        guard running else { return }

        if let ch = buffer.floatChannelData?[0] {
            var peak: Float = 0
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(ch[i])) }
            lock.lock(); _lastPeak = peak; lock.unlock()
        }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error else {
            log.error("mic conversion failed: \(error?.localizedDescription ?? "unknown")")
            return
        }
        let frames = Int(out.frameLength)
        guard frames > 0, let ptr = out.floatChannelData?[0] else { return }
        lock.lock(); _framesDelivered += frames; lock.unlock()
        onSamples?(Array(UnsafeBufferPointer(start: ptr, count: frames)))
    }
}
