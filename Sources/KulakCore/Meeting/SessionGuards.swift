import Foundation

/// Decides when a meeting recording should warn or stop itself, without ever touching
/// a real clock or a real timer.
///
/// Every decision here comes from `evaluate(elapsedSeconds:isSilent:)`, called
/// periodically by `RecordingSession` with the current elapsed time and whether both
/// channels are currently below the noise floor. Because time is a parameter rather
/// than something this type reads for itself, a test can walk a whole 4-hour meeting
/// in a handful of calls and assert exactly which event fires on which call — no
/// sleeping, no flakiness, no real timer to tear down.
///
/// Three independent guards, matched to what actually went wrong on 2026-09-03 and to
/// the ordinary ways a meeting recorder is left running by mistake:
///   - a maximum duration, so a forgotten recording cannot run forever;
///   - silence, so an empty room is not billed 25 minutes of Whisper for nothing;
///   - (meeting-ended detection lives in AppState, which already owns MeetDetector.)
/// Each event latches: it fires exactly once per crossing, so a caller that evaluates
/// every few seconds never has to de-duplicate a notice by hand.
public final class SessionGuards: @unchecked Sendable {

    public struct Configuration: Sendable, Equatable {
        /// UserDefaults key "maxRecordingMinutes", default 240 (4 h). The whole point
        /// of this guard: 2026-09-03 ran for 4.4 h past the end of a 2 h meeting.
        public var maxRecordingMinutes: Int
        /// Warn this many seconds before the max duration is reached.
        public var maxDurationWarningLead: TimeInterval
        /// Both channels quiet this long → a "still there?" notice with a Stop button.
        public var silenceWarnSeconds: TimeInterval
        /// Both channels quiet this long → stop automatically.
        public var silenceStopSeconds: TimeInterval

        public init(maxRecordingMinutes: Int = 240,
                    maxDurationWarningLead: TimeInterval = 300,
                    silenceWarnSeconds: TimeInterval = 600,
                    silenceStopSeconds: TimeInterval = 1800) {
            self.maxRecordingMinutes = maxRecordingMinutes
            self.maxDurationWarningLead = maxDurationWarningLead
            self.silenceWarnSeconds = silenceWarnSeconds
            self.silenceStopSeconds = silenceStopSeconds
        }
    }

    public enum Event: Sendable, Equatable {
        /// Fired once, `minutesLeft` before the recording stops itself.
        case approachingMaxDuration(minutesLeft: Int)
        /// Fired once when the max duration is reached; the caller stops and finalises.
        case maxDurationReached
        /// Fired once after `silenceWarnSeconds` of both channels under the floor.
        case silence(seconds: TimeInterval)
        /// Fired once after `silenceStopSeconds`; the caller stops.
        case silenceTimeout
    }

    public let configuration: Configuration

    private var warnedApproachingMax = false
    private var reachedMax = false
    private var silenceStartedAt: TimeInterval?
    private var warnedSilence = false
    private var stoppedForSilence = false
    private let lock = NSLock()

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Call periodically (every few seconds is plenty) with the seconds elapsed since
    /// the recording started and whether both enabled channels are currently below
    /// the noise floor. Returns every event newly crossed by this call, oldest first.
    @discardableResult
    public func evaluate(elapsedSeconds: TimeInterval, isSilent: Bool) -> [Event] {
        lock.lock(); defer { lock.unlock() }
        var events: [Event] = []
        let maxSeconds = TimeInterval(configuration.maxRecordingMinutes * 60)

        if !reachedMax {
            let remaining = maxSeconds - elapsedSeconds
            if remaining <= 0 {
                reachedMax = true
                events.append(.maxDurationReached)
            } else if !warnedApproachingMax, remaining <= configuration.maxDurationWarningLead {
                warnedApproachingMax = true
                events.append(.approachingMaxDuration(minutesLeft: Int((remaining / 60).rounded(.up))))
            }
        }

        if isSilent {
            let start = silenceStartedAt ?? elapsedSeconds
            silenceStartedAt = start
            let silentFor = elapsedSeconds - start
            if !stoppedForSilence, silentFor >= configuration.silenceStopSeconds {
                stoppedForSilence = true
                events.append(.silenceTimeout)
            } else if !warnedSilence, silentFor >= configuration.silenceWarnSeconds {
                warnedSilence = true
                events.append(.silence(seconds: silentFor))
            }
        } else {
            silenceStartedAt = nil
            warnedSilence = false
        }

        return events
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        warnedApproachingMax = false
        reachedMax = false
        silenceStartedAt = nil
        warnedSilence = false
        stoppedForSilence = false
    }
}

/// Tracks a per-channel noise floor the same way `StreamingChunker` does — a running
/// RMS estimate, biased downward and updated only during quiet stretches, so a long
/// stretch of talking cannot drag the threshold up — but persists for the whole
/// meeting instead of resetting at every chunk boundary, so the silence guard can ask
/// "is this channel speaking right now?" independent of Whisper's chunk cadence.
///
/// Locked because samples arrive on the recorder's own queue while the guard timer
/// reads `isSpeech` from a different one.
final class NoiseFloorTracker: @unchecked Sendable {
    private var floor: Float = 0.0015
    private let margin: Float = 3.2
    private var _isSpeech = false
    private let lock = NSLock()

    var isSpeech: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isSpeech
    }

    func ingest(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let rms = StreamingChunker.rms(samples, from: 0, count: samples.count)
        lock.lock()
        _isSpeech = rms > floor * margin
        if !_isSpeech {
            floor = max(0.00005, floor * 0.995 + rms * 0.005)
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        floor = 0.0015
        _isSpeech = false
        lock.unlock()
    }
}
