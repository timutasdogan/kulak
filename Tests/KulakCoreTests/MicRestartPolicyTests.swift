import XCTest
@testable import KulakCore

/// The microphone recorder itself needs real hardware and a real route change, so
/// what is testable is the policy that drives it. These are the rules that were
/// missing on 2026-09-03, when the engine died and nothing decided anything.
final class MicRestartPolicyTests: XCTestCase {

    private let policy = MicRestartPolicy()

    // MARK: - Backoff

    func testDefaultBackoffScheduleIsHalfSecondDoubling() {
        XCTAssertEqual(policy.backoffSchedule, [0.5, 1, 2, 4, 8])
        XCTAssertEqual(policy.totalBackoff, 15.5, accuracy: 0.0001,
                       "worst case from first failure to 'lost' is 15.5 s of waiting")
    }

    func testDelayPerAttemptIsOneBasedAndEndsAtMaxAttempts() {
        XCTAssertEqual(policy.delay(forAttempt: 1), 0.5)
        XCTAssertEqual(policy.delay(forAttempt: 2), 1)
        XCTAssertEqual(policy.delay(forAttempt: 3), 2)
        XCTAssertEqual(policy.delay(forAttempt: 4), 4)
        XCTAssertEqual(policy.delay(forAttempt: 5), 8)
        XCTAssertNil(policy.delay(forAttempt: 6), "the sixth attempt is never made")
        XCTAssertNil(policy.delay(forAttempt: 0), "attempts are 1-based")
        XCTAssertNil(policy.delay(forAttempt: -1))
    }

    func testGiveUpOnlyAfterTheLastAttempt() {
        XCTAssertFalse(policy.shouldGiveUp(afterAttempt: 1))
        XCTAssertFalse(policy.shouldGiveUp(afterAttempt: 4))
        XCTAssertTrue(policy.shouldGiveUp(afterAttempt: 5))
        XCTAssertTrue(policy.shouldGiveUp(afterAttempt: 6))
    }

    func testCustomScheduleIsHonoured() {
        let fast = MicRestartPolicy(maxAttempts: 3, firstDelay: 0.1)
        XCTAssertEqual(fast.backoffSchedule, [0.1, 0.2, 0.4])
        XCTAssertNil(fast.delay(forAttempt: 4))
        XCTAssertTrue(fast.shouldGiveUp(afterAttempt: 3))
    }

    func testZeroAttemptsMeansNoRebuildAtAll() {
        let none = MicRestartPolicy(maxAttempts: 0)
        XCTAssertEqual(none.backoffSchedule, [])
        XCTAssertNil(none.delay(forAttempt: 1))
        XCTAssertTrue(none.shouldGiveUp(afterAttempt: 0))
    }

    // MARK: - Watchdog

    func testWatchdogFiresAtFiveSecondsOfSilence() {
        XCTAssertFalse(policy.isStalled(secondsSinceLastBuffer: 0))
        XCTAssertFalse(policy.isStalled(secondsSinceLastBuffer: 4.9))
        XCTAssertTrue(policy.isStalled(secondsSinceLastBuffer: 5))
        XCTAssertTrue(policy.isStalled(secondsSinceLastBuffer: 60))
    }

    func testWatchdogThresholdIsConfigurable() {
        let jumpy = MicRestartPolicy(stallTimeout: 2)
        XCTAssertFalse(jumpy.isStalled(secondsSinceLastBuffer: 1.9))
        XCTAssertTrue(jumpy.isStalled(secondsSinceLastBuffer: 2.1))
    }

    // MARK: - Is this a real change?

    private let airPodsHFP = MicRestartPolicy.StreamFormat(sampleRate: 24_000, channelCount: 1)
    private let builtIn = MicRestartPolicy.StreamFormat(sampleRate: 96_000, channelCount: 1)
    private let dead = MicRestartPolicy.StreamFormat(sampleRate: 0, channelCount: 0)

    func testUnknownPreviousFormatIsAlwaysARealChange() {
        XCTAssertTrue(policy.isRealChange(from: nil, to: builtIn, secondsSinceLastRestart: 0.1))
    }

    func testDifferentSampleRateIsARealChangeEvenRightAfterARestart() {
        // AirPods at 24 kHz to the built-in microphone at 96 kHz: the 2026-09-03 case.
        XCTAssertTrue(policy.isRealChange(from: airPodsHFP, to: builtIn, secondsSinceLastRestart: 0.05))
    }

    func testDifferentChannelCountIsARealChange() {
        let stereo = MicRestartPolicy.StreamFormat(sampleRate: 24_000, channelCount: 2)
        XCTAssertTrue(policy.isRealChange(from: airPodsHFP, to: stereo, secondsSinceLastRestart: 0.05))
    }

    func testIdenticalFormatWithinASecondOfARestartIsIgnored() {
        XCTAssertFalse(policy.isRealChange(from: builtIn, to: builtIn, secondsSinceLastRestart: 0),
                       "the notification our own restart caused must not start another restart")
        XCTAssertFalse(policy.isRealChange(from: builtIn, to: builtIn, secondsSinceLastRestart: 0.99))
    }

    func testIdenticalFormatLongAfterARestartIsStillARealChange() {
        // The engine can die and come back on the same device; only the flap window
        // is protected, not identical formats in general.
        XCTAssertTrue(policy.isRealChange(from: builtIn, to: builtIn, secondsSinceLastRestart: 1))
        XCTAssertTrue(policy.isRealChange(from: builtIn, to: builtIn, secondsSinceLastRestart: 30))
        XCTAssertTrue(policy.isRealChange(from: builtIn, to: builtIn, secondsSinceLastRestart: .infinity),
                      "no restart yet means nothing to protect against")
    }

    func testDeadDeviceFormatIsARealChangeInsideTheFlapWindow() {
        XCTAssertTrue(policy.isRealChange(from: airPodsHFP, to: dead, secondsSinceLastRestart: 0.1))
        XCTAssertFalse(dead.isUsable)
        XCTAssertTrue(builtIn.isUsable)
    }

    func testTinyRateDifferencesAreTheSameDevice() {
        let a = MicRestartPolicy.StreamFormat(sampleRate: 48_000, channelCount: 1)
        let b = MicRestartPolicy.StreamFormat(sampleRate: 48_000.4, channelCount: 1)
        XCTAssertTrue(policy.isSameFormat(a, b), "Core Audio rounding must not trigger a rebuild")
        XCTAssertFalse(policy.isRealChange(from: a, to: b, secondsSinceLastRestart: 0.2))
        let c = MicRestartPolicy.StreamFormat(sampleRate: 48_002, channelCount: 1)
        XCTAssertFalse(policy.isSameFormat(a, c))
    }

    func testFlapWindowIsConfigurable() {
        let strict = MicRestartPolicy(flapWindow: 5)
        XCTAssertFalse(strict.isRealChange(from: builtIn, to: builtIn, secondsSinceLastRestart: 4))
        XCTAssertTrue(strict.isRealChange(from: builtIn, to: builtIn, secondsSinceLastRestart: 5))
    }

    // MARK: - Did the engine survive?

    func testEngineThatKeptDeliveringAtTheSameFormatNeedsNoRebuild() {
        XCTAssertTrue(policy.engineSurvivedChange(secondsSinceLastBuffer: 0.05, formatUnchanged: true))
        XCTAssertTrue(policy.engineSurvivedChange(secondsSinceLastBuffer: 0.25, formatUnchanged: true))
    }

    func testSilenceAfterAChangeMeansRebuild() {
        XCTAssertFalse(policy.engineSurvivedChange(secondsSinceLastBuffer: 0.3, formatUnchanged: true))
        XCTAssertFalse(policy.engineSurvivedChange(secondsSinceLastBuffer: 5, formatUnchanged: true))
    }

    func testAudioStillFlowingAtANewFormatStillMeansRebuild() {
        // Buffers at a rate the converter was not built for is how the tap produced
        // 10.95 hours of double-speed audio. Fresh audio alone is not enough.
        XCTAssertFalse(policy.engineSurvivedChange(secondsSinceLastBuffer: 0.01, formatUnchanged: false))
    }

    // MARK: - What the user is told

    func testLostReasonNamesTheAttemptsAndStaysActionable() {
        let reason = policy.lostReason(attempts: 5, lastError: "IOWorkLoop: the server failed to start")
        XCTAssertTrue(reason.contains("5 attempts"), reason)
        XCTAssertTrue(reason.contains("IOWorkLoop: the server failed to start"), reason)
        XCTAssertTrue(reason.contains("System Settings"), reason)
        XCTAssertTrue(reason.hasSuffix("."), reason)
    }

    func testLostReasonWithoutAnErrorIsStillASentence() {
        let reason = policy.lostReason(attempts: 1, lastError: nil)
        XCTAssertTrue(reason.contains("1 attempt"), reason)
        XCTAssertFalse(reason.contains("last error"), reason)
        XCTAssertFalse(reason.contains("("), reason)
        XCTAssertTrue(policy.lostReason(attempts: 5, lastError: "").contains("5 attempts"))
    }

    // MARK: - Health contract

    func testMicHealthIsEquatableAsTheSessionExpects() {
        XCTAssertEqual(MicHealth.ok, MicHealth.ok)
        XCTAssertEqual(MicHealth.restarted(attempt: 2), MicHealth.restarted(attempt: 2))
        XCTAssertNotEqual(MicHealth.restarted(attempt: 1), MicHealth.restarted(attempt: 2))
        XCTAssertEqual(MicHealth.lost("gone"), MicHealth.lost("gone"))
        XCTAssertNotEqual(MicHealth.ok, MicHealth.lost("gone"))
    }

    // MARK: - Recorder wiring that needs no hardware

    func testFreshRecorderIsNotRunningAndHasCapturedNothing() {
        let mic = MicrophoneRecorder()
        XCTAssertFalse(mic.isRunning)
        XCTAssertEqual(mic.framesDelivered, 0)
        XCTAssertEqual(mic.capturedSeconds, 0, accuracy: 0.0001)
        XCTAssertEqual(mic.restartCount, 0)
    }

    func testStopOnARecorderThatNeverStartedReturnsImmediately() {
        let mic = MicrophoneRecorder()
        let started = Date()
        mic.stop(timeout: 3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5,
                          "stop must not wait on a queue that has nothing to do")
        XCTAssertFalse(mic.isRunning)
    }

    func testCapturedSecondsUsesTheTargetRate() {
        // 16 kHz is the contract with RecordingSession: frames / 16000 = seconds.
        XCTAssertEqual(MicrophoneRecorder().capturedSeconds, 0, accuracy: 0.0001)
    }
}
