import Foundation

/// Every decision behind microphone recovery, with no AVFoundation in it.
///
/// The recorder itself can only be exercised with real hardware and a real route
/// change, which is exactly why the thinking lives here: the backoff schedule, the
/// give-up rule, the silence threshold and "is this notification a real change or a
/// flap?" are all pure functions that unit tests can pin down.
public struct MicRestartPolicy: Sendable, Equatable {

    /// The two numbers that decide whether the input hardware is still the same one.
    /// Deliberately not AVAudioFormat: this has to be constructible in a test.
    public struct StreamFormat: Sendable, Equatable {
        public var sampleRate: Double
        public var channelCount: Int

        public init(sampleRate: Double, channelCount: Int) {
            self.sampleRate = sampleRate
            self.channelCount = channelCount
        }

        /// A dead engine reports zeroes. Treated as "not a usable format".
        public var isUsable: Bool { sampleRate > 0 && channelCount > 0 }
    }

    /// How many times the engine is rebuilt before the microphone is called lost.
    public var maxAttempts: Int
    /// Delay before the first rebuild. Every further attempt doubles it, so the
    /// default schedule is 0.5, 1, 2, 4, 8 seconds: fast enough to catch a normal
    /// AirPods-to-built-in switch, slow enough not to fight the HAL while it
    /// rebuilds a Bluetooth device.
    public var firstDelay: TimeInterval
    /// No buffer for this long while the recorder believes it is running means the
    /// engine died without posting a configuration change. Seen on route flaps.
    public var stallTimeout: TimeInterval
    /// A configuration change that reports the SAME format this soon after the last
    /// restart is the tail of the restart we just did, not a new route change.
    public var flapWindow: TimeInterval
    /// Core Audio hands back 48000.000001 often enough that exact equality would
    /// turn every notification into a restart.
    public var sampleRateTolerance: Double
    /// After a change is accepted, audio this fresh means the engine came through it
    /// alive and no rebuild is needed. A rebuild is never free: it costs the audio in
    /// the gap and, on AirPods, releasing the microphone flips them back to A2DP,
    /// which posts yet another change.
    public var settleGrace: TimeInterval

    public init(maxAttempts: Int = 5,
                firstDelay: TimeInterval = 0.5,
                stallTimeout: TimeInterval = 5,
                flapWindow: TimeInterval = 1,
                sampleRateTolerance: Double = 1,
                settleGrace: TimeInterval = 0.25) {
        self.maxAttempts = maxAttempts
        self.firstDelay = firstDelay
        self.stallTimeout = stallTimeout
        self.flapWindow = flapWindow
        self.sampleRateTolerance = sampleRateTolerance
        self.settleGrace = settleGrace
    }

    // MARK: - Backoff

    /// The whole schedule, for logging and for tests that want to see it at once.
    public var backoffSchedule: [TimeInterval] {
        guard maxAttempts > 0 else { return [] }
        return (1...maxAttempts).compactMap { delay(forAttempt: $0) }
    }

    /// Seconds to wait before rebuild number `attempt` (1-based), or nil when that
    /// attempt is past the end of the schedule.
    public func delay(forAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 1, attempt <= maxAttempts else { return nil }
        return firstDelay * pow(2, Double(attempt - 1))
    }

    /// Worst case time from the first failure to declaring the microphone lost,
    /// not counting the time Core Audio itself takes. 15.5 s with the defaults.
    public var totalBackoff: TimeInterval { backoffSchedule.reduce(0, +) }

    /// True once `attempt` was the last one we are willing to make.
    public func shouldGiveUp(afterAttempt attempt: Int) -> Bool { attempt >= maxAttempts }

    // MARK: - Watchdog

    /// Some route changes post no notification at all: the tap simply stops firing
    /// while `isRunning` stays true. That is the 2026-09-03 failure, so silence is
    /// treated as a configuration change.
    public func isStalled(secondsSinceLastBuffer: TimeInterval) -> Bool {
        secondsSinceLastBuffer >= stallTimeout
    }

    // MARK: - Is this a real change?

    /// Decide whether a configuration-change notification deserves a full rebuild.
    ///
    /// - Parameters:
    ///   - old: the format the current tap was installed with, nil if unknown.
    ///   - new: the format the input node reports now. Zeroes mean the device died.
    ///   - secondsSinceLastRestart: how long the current engine has been running.
    ///     The recorder measures it from the last engine start, restart or not,
    ///     because every engine posts one of these notifications while coming up.
    ///     `.infinity` when no engine has started yet.
    ///
    /// Rebuilding on a genuinely identical format right after a restart is how a
    /// recorder ends up in a restart loop, so that one case is ignored. Everything
    /// else, including an unusable format, is a real change.
    public func isRealChange(from old: StreamFormat?,
                             to new: StreamFormat,
                             secondsSinceLastRestart: TimeInterval) -> Bool {
        guard let old else { return true }
        if !isSameFormat(old, new) { return true }
        return secondsSinceLastRestart >= flapWindow
    }

    /// Same device, as far as the audio format can tell.
    public func isSameFormat(_ a: StreamFormat, _ b: StreamFormat) -> Bool {
        a.channelCount == b.channelCount && abs(a.sampleRate - b.sampleRate) <= sampleRateTolerance
    }

    /// After waiting out the first backoff step, decide whether the engine is still
    /// alive and the rebuild can be skipped.
    ///
    /// Both halves matter. Audio still arriving proves the tap survived; the format
    /// still matching proves it is arriving at the rate the converter was built for,
    /// which is the mistake that produced 10.95 hours of double-speed audio on the
    /// tap side. Either one alone would be a wrong answer.
    public func engineSurvivedChange(secondsSinceLastBuffer: TimeInterval, formatUnchanged: Bool) -> Bool {
        formatUnchanged && secondsSinceLastBuffer <= settleGrace
    }

    // MARK: - Words for the user

    /// The sentence that reaches the UI when the microphone does not come back.
    /// It names the number of attempts and what the person can do about it.
    public func lostReason(attempts: Int, lastError: String?) -> String {
        let tries = attempts == 1 ? "1 attempt" : "\(attempts) attempts"
        var text = "The microphone stopped and did not come back after \(tries)"
        if let lastError, !lastError.isEmpty {
            text += " (last error: \(lastError))"
        }
        text += ". Check the input device in System Settings › Sound, then start a new recording."
        return text
    }
}
