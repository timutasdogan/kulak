import Foundation

/// Watches the rate audio is *actually* arriving at, so a capture device that changes
/// its sample rate mid-session is caught even when Core Audio never says a word.
///
/// Why this exists, in measured numbers: on 2026-09-03 the source rate was measured
/// once at start (24,000 Hz, because AirPods run the HFP profile at 24 kHz while some
/// app holds their microphone). When the microphone was released the AirPods returned
/// to A2DP at 48,000 Hz, the aggregate device followed, and the converter kept dividing
/// by 24,000. From that second on the tap produced exactly 2.000 seconds of audio per
/// wall-clock second: 6.5 hours of meeting became a 10.95 hour file, pitch doubled and
/// useless to Whisper. Nothing in the app noticed for 4.4 hours. Property listeners are
/// the first line of defence; this watchdog is the one that does not depend on the HAL
/// telling the truth.
///
/// The type is deliberately pure: no Core Audio, no clock, no queue, no I/O. Everything
/// it knows arrives through `observe(...)`, which is what makes every threshold in here
/// testable against synthetic sequences instead of against a pair of AirPods.
///
/// The measurement is bytes over time, the same trick `ProcessTapRecorder`'s calibration
/// uses, because on this platform `kAudioTapPropertyFormat` and the aggregate's stream
/// formats all disagree with what the IO proc delivers.
public struct RateWatchdog: Sendable {

    /// Every number the watchdog decides with, in one place so a caller can loosen
    /// them without editing the logic.
    public struct Options: Sendable, Equatable {
        /// Length of one judgement window, in seconds. Long enough that a single late
        /// IO callback cannot move the average, short enough to catch a rate flip
        /// within a couple of sentences of speech.
        public var window: Double
        /// Relative difference from the configured rate that counts as drift.
        /// 5% is far above device jitter and far below the 100% (2x) failure we are
        /// hunting; a 48 kHz device read as 44.1 kHz is 8.8% out and is also caught.
        public var tolerance: Double
        /// How many consecutive windows must disagree before we report. Two windows
        /// means a rate flip is reported within `2 * window` of happening and a single
        /// noisy window (a device restarting, a burst after a hiccup) is not enough.
        public var windowsBeforeReporting: Int
        /// A window is only judged once audio has genuinely flowed for this long inside
        /// it. Without this rule a pause in delivery would look exactly like a halved
        /// sample rate and we would "fix" a device that was merely quiet.
        public var minimumActiveSecondsPerWindow: Double
        /// A stretch of ticks with no audio counts as a real gap only once it lasts this
        /// long. Shorter stretches are ordinary delivery jitter: an IO buffer of 4,096
        /// frames arrives every 85 ms at 48 kHz and every 170 ms at 24 kHz, so at a
        /// 100 ms tick some ticks legitimately see nothing and the next one sees double.
        /// Treating those as gaps would halve the denominator and invent a 2x drift out
        /// of a perfectly healthy device.
        public var idleGraceSeconds: Double
        /// The rate the converter is producing, used for the delivered-vs-wall ratio.
        public var targetSampleRate: Double

        public init(window: Double = 5,
                    tolerance: Double = 0.05,
                    windowsBeforeReporting: Int = 2,
                    minimumActiveSecondsPerWindow: Double = 2,
                    idleGraceSeconds: Double = 0.5,
                    targetSampleRate: Double = 16_000) {
            self.window = window
            self.tolerance = tolerance
            self.windowsBeforeReporting = windowsBeforeReporting
            self.minimumActiveSecondsPerWindow = minimumActiveSecondsPerWindow
            self.idleGraceSeconds = idleGraceSeconds
            self.targetSampleRate = targetSampleRate
        }
    }

    /// What the watchdog thinks after one tick.
    public enum Verdict: Sendable, Equatable {
        case ok
        /// The measured source rate has disagreed with the configured rate for
        /// `windowsBeforeReporting` windows in a row. Carries the measured rate so the
        /// caller can log the two numbers side by side; the caller still re-measures
        /// properly before rebuilding the converter.
        case drift(measuredRate: Double)
    }

    /// One consumer tick, reduced to the deltas that matter.
    private struct Interval {
        let end: Double
        let duration: Double
        let rawFloats: Int
        let delivered: Int
        /// True when audio actually arrived in this interval. Intervals with no audio
        /// are excluded from the rate measurement (see `minimumActiveSecondsPerWindow`).
        var isActive: Bool { rawFloats > 0 }
    }

    public let options: Options

    /// The rate the converter is currently configured for. Updated by `reconfigure`.
    public private(set) var configuredRate: Double
    /// Source rate measured over the current window, or nil while no audio has arrived.
    public private(set) var measuredRate: Double?
    /// Seconds of 16 kHz audio delivered per second of wall clock over the current
    /// window. 1.0 is healthy; the 2026-09-03 failure sat at exactly 2.000.
    public private(set) var deliveredRatio: Double?
    /// How long the IO proc has delivered nothing at all. A running Core Audio device
    /// hands over zero-filled buffers during silence, so this only grows when the
    /// device has genuinely stopped calling us, which is what a stall is.
    public private(set) var secondsSinceData: Double = 0
    /// Windows in a row that disagreed with the configured rate. Diagnostic only.
    public private(set) var consecutiveDriftWindows: Int = 0

    private var intervals: [Interval] = []
    private var previous: (wall: Double, rawFloats: Int, delivered: Int)?
    private var lastDataWall: Double?
    private var nextWindowClose: Double

    public init(configuredRate: Double,
                options: Options = Options(),
                startWallSeconds: Double = 0) {
        self.configuredRate = configuredRate
        self.options = options
        self.nextWindowClose = startWallSeconds + options.window
    }

    /// Feed one consumer tick.
    ///
    /// All three counters are cumulative totals since the recorder started, exactly as
    /// `ProcessTapRecorder` exposes them, so a caller cannot get the bookkeeping wrong
    /// by forgetting to reset a delta.
    ///
    /// - Parameters:
    ///   - rawFloatsReceived: total float values the IO proc has written, all channels.
    ///   - channels: channels in the source stream; the divisor that turns floats into frames.
    ///   - wallSeconds: seconds since start, from a monotonic clock.
    ///   - framesDelivered: total 16 kHz frames handed to the caller.
    @discardableResult
    public mutating func observe(rawFloatsReceived: Int,
                                 channels: Int,
                                 wallSeconds: Double,
                                 framesDelivered: Int) -> Verdict {
        guard channels > 0 else { return .ok }

        guard let prev = previous else {
            // First tick only establishes the baseline: the counters are cumulative and
            // include whatever arrived during start-up calibration, which is not ours to
            // measure.
            previous = (wallSeconds, rawFloatsReceived, framesDelivered)
            lastDataWall = wallSeconds
            secondsSinceData = 0
            nextWindowClose = wallSeconds + options.window
            return .ok
        }

        let duration = wallSeconds - prev.wall
        // A tick that did not advance the clock (or went backwards) carries no
        // information and must never divide anything.
        guard duration > 0 else { return .ok }

        // max(0, ...) guards against a counter that was reset behind our back; the
        // alternative is a negative rate, which would read as catastrophic drift.
        let rawDelta = max(0, rawFloatsReceived - prev.rawFloats)
        let deliveredDelta = max(0, framesDelivered - prev.delivered)
        previous = (wallSeconds, rawFloatsReceived, framesDelivered)

        intervals.append(Interval(end: wallSeconds, duration: duration,
                                  rawFloats: rawDelta, delivered: deliveredDelta))
        if rawDelta > 0 { lastDataWall = wallSeconds }
        secondsSinceData = wallSeconds - (lastDataWall ?? wallSeconds)

        // Slide the window forward. At a 100 ms tick this holds ~50 intervals, so the
        // removeFirst cost is noise next to the audio conversion happening beside it.
        let cutoff = wallSeconds - options.window
        while let oldest = intervals.first, oldest.end <= cutoff {
            intervals.removeFirst()
        }

        var windowSeconds = 0.0
        var deliveredFrames = 0
        for interval in intervals {
            windowSeconds += interval.duration
            deliveredFrames += interval.delivered
        }

        // Measure over the part of the window where audio was flowing.
        //
        // Trailing silence is cut off rather than divided by: the floats for the ticks
        // after the last delivery have not arrived yet, so counting their time would
        // understate the rate by up to a whole IO buffer. Interior silence shorter than
        // the grace period is kept, because its audio does turn up in the next tick's
        // delta and dropping it would overstate the rate instead. Only a real gap, half
        // a second or more of nothing, is removed from the denominator.
        var lastActive = intervals.count
        while lastActive > 0, !intervals[lastActive - 1].isActive { lastActive -= 1 }

        var activeSeconds = 0.0
        var activeFloats = 0
        var index = 0
        while index < lastActive {
            if intervals[index].isActive {
                activeSeconds += intervals[index].duration
                activeFloats += intervals[index].rawFloats
                index += 1
                continue
            }
            var runEnd = index
            var runSeconds = 0.0
            while runEnd < lastActive, !intervals[runEnd].isActive {
                runSeconds += intervals[runEnd].duration
                runEnd += 1
            }
            if runSeconds < options.idleGraceSeconds { activeSeconds += runSeconds }
            index = runEnd
        }

        measuredRate = activeSeconds > 0 ? Double(activeFloats) / Double(channels) / activeSeconds : nil
        // The delivered ratio deliberately uses the whole window, gaps included: it
        // answers "how much audio is this recorder writing per second of the user's
        // life", which is the number that was 2.000 during the runaway.
        deliveredRatio = (windowSeconds > 0 && options.targetSampleRate > 0)
            ? Double(deliveredFrames) / options.targetSampleRate / windowSeconds
            : nil

        // Judgement happens once per window, not once per tick: "two consecutive
        // windows" has to mean two independent looks at the audio, otherwise two ticks
        // 100 ms apart would satisfy it and a single hiccup would trigger a rebuild.
        guard wallSeconds >= nextWindowClose else { return .ok }
        guard configuredRate > 0,
              let rate = measuredRate,
              activeSeconds >= options.minimumActiveSecondsPerWindow else {
            // Not enough audio to judge. Leave the window open rather than counting a
            // quiet stretch as either healthy or broken.
            return .ok
        }
        nextWindowClose = wallSeconds + options.window

        let error = abs(rate - configuredRate) / configuredRate
        guard error > options.tolerance else {
            consecutiveDriftWindows = 0
            return .ok
        }
        consecutiveDriftWindows += 1
        guard consecutiveDriftWindows >= options.windowsBeforeReporting else { return .ok }
        // Report once. The caller re-calibrates and calls reconfigure(); if it chooses
        // not to, the drift has to prove itself over another two windows before we
        // shout again.
        consecutiveDriftWindows = 0
        return .drift(measuredRate: rate)
    }

    /// Point the watchdog at a new configured rate and forget everything it saw at the
    /// old one. Called after a re-calibration; mixing the two sides of a rate change in
    /// one window would report drift that has already been fixed.
    public mutating func reconfigure(rate: Double, atWallSeconds wallSeconds: Double) {
        configuredRate = rate
        intervals.removeAll(keepingCapacity: true)
        previous = nil
        lastDataWall = wallSeconds
        secondsSinceData = 0
        consecutiveDriftWindows = 0
        measuredRate = nil
        deliveredRatio = nil
        nextWindowClose = wallSeconds + options.window
    }
}
