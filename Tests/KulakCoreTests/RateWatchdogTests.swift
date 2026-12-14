import XCTest
@testable import KulakCore

/// Tests for the capture-rate watchdog.
///
/// Every case is a synthetic tap: no Core Audio, no hardware, no sleeping. The
/// simulator below produces the same three cumulative counters `ProcessTapRecorder`
/// hands the watchdog on every consumer tick, so a scenario here is exactly the
/// arithmetic the recorder will see at 3 a.m. with a pair of AirPods.
final class RateWatchdogTests: XCTestCase {

    // MARK: - Simulator

    /// A fake tap. `converterRate` is what the recorder *believes* the source rate is;
    /// `sourceRate` in each step is what the device is *really* doing. Feeding the two
    /// apart is how the 2026-09-03 runaway is reproduced.
    private struct TapSimulator {
        let channels: Int
        var converterRate: Double
        var wall: Double = 0
        var rawFloats: Int = 0
        var framesDelivered: Int = 0
        /// Audio produced but not yet handed over, so a tick can deliver nothing and the
        /// next one deliver double: that is what a device with an IO buffer longer than
        /// the consumer's tick actually does.
        var pending: Double = 0

        mutating func advance(seconds: Double, sourceRate: Double, dataFlowing: Bool, flush: Bool = true) {
            wall += seconds
            guard dataFlowing, sourceRate > 0 else { return }
            pending += sourceRate * seconds
            guard flush else { return }
            let frames = pending
            pending = 0
            rawFloats += Int((frames * Double(channels)).rounded())
            // The converter divides by the rate it was configured with, which is the
            // whole bug: at 48 kHz source and a 24 kHz configuration this delivers two
            // seconds of 16 kHz audio per second of wall clock.
            framesDelivered += Int((frames / converterRate * 16_000).rounded())
        }
    }

    /// Drives a watchdog through a scenario and records every drift report.
    private final class Driver {
        var watchdog: RateWatchdog
        var sim: TapSimulator
        private(set) var drifts: [(time: Double, measuredRate: Double)] = []
        /// Deterministic pseudo-random source, so a jitter test that passes today
        /// passes tomorrow. Numerical Recipes LCG constants.
        private var seed: UInt64 = 0x5EED
        private var tickIndex = 0

        init(configuredRate: Double,
             channels: Int = 2,
             options: RateWatchdog.Options = RateWatchdog.Options()) {
            self.watchdog = RateWatchdog(configuredRate: configuredRate, options: options, startWallSeconds: 0)
            self.sim = TapSimulator(channels: channels, converterRate: configuredRate)
        }

        private func nextUnit() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(UInt64(1) << 53)   // [0, 1)
        }

        /// Run for `seconds`, ticking every `tick` seconds.
        /// - Parameters:
        ///   - flowing: false means the IO proc delivered nothing at all (a gap).
        ///   - observing: false means the consumer itself did not run, so the watchdog
        ///     never even saw the ticks. Both shapes of gap must be survivable.
        ///   - jitter: relative rate wobble applied per tick, e.g. 0.03 for ±3%.
        ///   - burstEvery: deliver accumulated audio only on every n-th tick.
        func run(seconds: Double,
                 sourceRate: Double,
                 flowing: Bool = true,
                 observing: Bool = true,
                 jitter: Double = 0,
                 burstEvery: Int = 1,
                 tick: Double = 0.1) {
            var remaining = seconds
            while remaining > 1e-9 {
                let step = min(tick, remaining)
                remaining -= step
                tickIndex += 1
                let rate = jitter > 0 ? sourceRate * (1 + (nextUnit() * 2 - 1) * jitter) : sourceRate
                let flush = burstEvery <= 1 || tickIndex % burstEvery == 0
                sim.advance(seconds: step, sourceRate: rate, dataFlowing: flowing, flush: flush)
                guard observing else { continue }
                let verdict = watchdog.observe(rawFloatsReceived: sim.rawFloats,
                                               channels: sim.channels,
                                               wallSeconds: sim.wall,
                                               framesDelivered: sim.framesDelivered)
                if case .drift(let measured) = verdict {
                    drifts.append((sim.wall, measured))
                }
            }
        }

        /// What the recorder does after a drift report: re-measure, rebuild, tell the
        /// watchdog what the converter now believes.
        func recalibrate(to rate: Double) {
            sim.converterRate = rate
            watchdog.reconfigure(rate: rate, atWallSeconds: sim.wall)
        }
    }

    // MARK: - The four scenarios named in the brief

    /// Steady 24 kHz, the AirPods-with-microphone-open case. Must stay silent.
    func testSteady24kNeverReportsDrift() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 60, sourceRate: 24_000)

        XCTAssertTrue(driver.drifts.isEmpty, "steady 24 kHz reported drift: \(driver.drifts)")
        XCTAssertEqual(driver.watchdog.measuredRate ?? 0, 24_000, accuracy: 50)
        XCTAssertEqual(driver.watchdog.deliveredRatio ?? 0, 1.0, accuracy: 0.01)
        XCTAssertEqual(driver.watchdog.secondsSinceData, 0, accuracy: 0.001)
    }

    /// The 2026-09-03 failure: the AirPods leave HFP for A2DP at t = 12 s and the source
    /// doubles to 48 kHz while the converter still divides by 24 kHz. Two windows must
    /// notice, and the report must land no later than t = 22 s.
    func testJumpTo48kIsReportedWithinTenSeconds() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 12, sourceRate: 24_000)
        let beforeJump = driver.drifts.count
        driver.run(seconds: 18, sourceRate: 48_000)

        XCTAssertEqual(beforeJump, 0, "reported drift before the rate ever changed")
        guard let first = driver.drifts.first else {
            return XCTFail("a 2x rate jump was never reported")
        }
        XCTAssertGreaterThan(first.time, 12, "reported before the jump happened")
        XCTAssertLessThanOrEqual(first.time, 22, "took \(first.time) s to notice a 2x rate jump")
        XCTAssertEqual(first.measuredRate, 48_000, accuracy: 48_000 * 0.05)
        // The number the user would have seen in the file: two seconds of audio per
        // second of meeting.
        XCTAssertEqual(driver.watchdog.deliveredRatio ?? 0, 2.0, accuracy: 0.05)
    }

    /// Ordinary device wobble. A recorder that rebuilds its converter every few seconds
    /// is worse than one that never does, so ±3% must never be enough.
    func testThreePercentJitterNeverReportsDrift() {
        let driver = Driver(configuredRate: 48_000)
        driver.run(seconds: 120, sourceRate: 48_000, jitter: 0.03)

        XCTAssertTrue(driver.drifts.isEmpty, "±3% jitter reported drift: \(driver.drifts)")
        XCTAssertEqual(driver.watchdog.measuredRate ?? 0, 48_000, accuracy: 48_000 * 0.03)
    }

    /// Two seconds with no audio at all, the consumer still ticking. A gap makes the
    /// naive "floats over wall clock" measurement read 60% of the true rate, which would
    /// have triggered a pointless rebuild; only intervals that carried audio count.
    func testTwoSecondGapDoesNotReportDrift() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 10, sourceRate: 24_000)
        driver.run(seconds: 2, sourceRate: 24_000, flowing: false)
        driver.run(seconds: 15, sourceRate: 24_000)

        XCTAssertTrue(driver.drifts.isEmpty, "a 2 s gap reported drift: \(driver.drifts)")
        XCTAssertEqual(driver.watchdog.measuredRate ?? 0, 24_000, accuracy: 50)
    }

    /// The other shape of the same gap: the consumer queue itself was blocked for two
    /// seconds, so the watchdog saw one tick with a 2 s delta and no new audio.
    func testTwoSecondConsumerStallDoesNotReportDrift() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 10, sourceRate: 24_000)
        driver.run(seconds: 2, sourceRate: 24_000, flowing: false, observing: false)
        driver.run(seconds: 15, sourceRate: 24_000)

        XCTAssertTrue(driver.drifts.isEmpty, "a 2 s consumer stall reported drift: \(driver.drifts)")
    }

    /// A device whose IO buffer is longer than the consumer's 100 ms tick delivers
    /// nothing on some ticks and double on the next. That is healthy, and an earlier
    /// version of this watchdog read it as a 3x rate and rebuilt the converter every
    /// ten seconds.
    func testBurstyDeliveryNeverReportsDrift() {
        for burst in [2, 3, 4] {
            let driver = Driver(configuredRate: 48_000)
            driver.run(seconds: 60, sourceRate: 48_000, burstEvery: burst)
            XCTAssertTrue(driver.drifts.isEmpty, "delivery every \(burst) ticks reported drift: \(driver.drifts)")
            XCTAssertEqual(driver.watchdog.measuredRate ?? 0, 48_000, accuracy: 48_000 * 0.05,
                           "delivery every \(burst) ticks measured the rate wrong")
        }
    }

    /// Bursty delivery must not hide a real rate change either.
    func testBurstyDeliveryStillCatchesARealJump() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 12, sourceRate: 24_000, burstEvery: 3)
        driver.run(seconds: 18, sourceRate: 48_000, burstEvery: 3)
        guard let first = driver.drifts.first else { return XCTFail("bursty delivery hid a 2x rate jump") }
        XCTAssertLessThanOrEqual(first.time, 22)
    }

    // MARK: - The rules around those scenarios

    /// A single bad window is not a verdict. A two-second excursion followed by a clean
    /// window must reset the counter.
    func testSingleBadWindowIsNotEnough() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 12, sourceRate: 24_000)
        driver.run(seconds: 2, sourceRate: 48_000)
        driver.run(seconds: 16, sourceRate: 24_000)

        XCTAssertTrue(driver.drifts.isEmpty, "one bad window was treated as drift: \(driver.drifts)")
    }

    /// Drift is reported once, not on every tick after it: the caller gets one event,
    /// re-calibrates, and the watchdog starts clean at the new rate.
    func testDriftIsReportedOnceAndClearsAfterRecalibration() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 12, sourceRate: 24_000)
        driver.run(seconds: 18, sourceRate: 48_000)
        XCTAssertEqual(driver.drifts.count, 1, "drift was reported \(driver.drifts.count) times")

        driver.recalibrate(to: 48_000)
        driver.run(seconds: 60, sourceRate: 48_000)

        XCTAssertEqual(driver.drifts.count, 1, "kept reporting drift after the rate was fixed")
        XCTAssertEqual(driver.watchdog.configuredRate, 48_000)
        XCTAssertEqual(driver.watchdog.deliveredRatio ?? 0, 1.0, accuracy: 0.01)
    }

    /// The halved case: built-in speakers at 96 kHz swapped for a headset at 48 kHz.
    /// Audio then arrives at half the expected rate and the file runs slow.
    func testHalvedRateIsAlsoReported() {
        let driver = Driver(configuredRate: 96_000)
        driver.run(seconds: 12, sourceRate: 96_000)
        driver.run(seconds: 18, sourceRate: 48_000)

        guard let first = driver.drifts.first else { return XCTFail("a halved rate was never reported") }
        XCTAssertLessThanOrEqual(first.time, 22)
        XCTAssertEqual(first.measuredRate, 48_000, accuracy: 48_000 * 0.05)
        XCTAssertEqual(driver.watchdog.deliveredRatio ?? 0, 0.5, accuracy: 0.05)
    }

    /// 44,100 read as 48,000 is 8.1% out: audible drift over an hour, and inside the
    /// range the tolerance is meant to catch.
    func testEightPercentMismatchIsReported() {
        let driver = Driver(configuredRate: 48_000)
        driver.run(seconds: 12, sourceRate: 48_000)
        driver.run(seconds: 18, sourceRate: 44_100)

        XCTAssertFalse(driver.drifts.isEmpty, "a 8% rate mismatch was not reported")
    }

    /// Stall detection is the recorder's job, but the number it decides with is this
    /// one: 12 s of ticks with no audio must show up as 12 s since data, and must not
    /// be confused with drift.
    func testSecondsSinceDataTracksAStall() {
        let driver = Driver(configuredRate: 24_000)
        driver.run(seconds: 10, sourceRate: 24_000)
        XCTAssertEqual(driver.watchdog.secondsSinceData, 0, accuracy: 0.001)

        driver.run(seconds: 12, sourceRate: 24_000, flowing: false)
        XCTAssertEqual(driver.watchdog.secondsSinceData, 12, accuracy: 0.15)
        XCTAssertTrue(driver.drifts.isEmpty, "a stall was reported as drift")

        driver.run(seconds: 1, sourceRate: 24_000)
        XCTAssertEqual(driver.watchdog.secondsSinceData, 0, accuracy: 0.001)
    }

    // MARK: - Defensive input

    /// Nonsense from the caller must not become a verdict: a zero channel count, a
    /// clock that did not move, and a counter that went backwards.
    func testDegenerateInputIsIgnored() {
        var watchdog = RateWatchdog(configuredRate: 48_000)
        XCTAssertEqual(watchdog.observe(rawFloatsReceived: 0, channels: 0, wallSeconds: 0.1, framesDelivered: 0), .ok)
        XCTAssertEqual(watchdog.observe(rawFloatsReceived: 0, channels: 2, wallSeconds: 0.1, framesDelivered: 0), .ok)
        XCTAssertEqual(watchdog.observe(rawFloatsReceived: 9_600, channels: 2, wallSeconds: 0.1, framesDelivered: 0), .ok)
        // Clock frozen, then rewound. Neither may divide anything.
        XCTAssertEqual(watchdog.observe(rawFloatsReceived: 19_200, channels: 2, wallSeconds: 0.1, framesDelivered: 0), .ok)
        XCTAssertEqual(watchdog.observe(rawFloatsReceived: 19_200, channels: 2, wallSeconds: 0.0, framesDelivered: 0), .ok)
        XCTAssertNil(watchdog.measuredRate)

        // A counter that resets (a restarted IO proc) must read as "no audio", never as
        // a negative rate.
        var reset = RateWatchdog(configuredRate: 48_000)
        _ = reset.observe(rawFloatsReceived: 1_000_000, channels: 2, wallSeconds: 1, framesDelivered: 300_000)
        XCTAssertEqual(reset.observe(rawFloatsReceived: 0, channels: 2, wallSeconds: 1.1, framesDelivered: 0), .ok)
        XCTAssertNil(reset.measuredRate)
    }

    /// A configured rate of zero (calibration never succeeded) must not divide by zero.
    func testUnknownConfiguredRateNeverReports() {
        let driver = Driver(configuredRate: 0)
        driver.sim.converterRate = 24_000      // the converter has to divide by something
        driver.run(seconds: 40, sourceRate: 48_000)

        XCTAssertTrue(driver.drifts.isEmpty)
        XCTAssertEqual(driver.watchdog.measuredRate ?? 0, 48_000, accuracy: 100)
    }
}
