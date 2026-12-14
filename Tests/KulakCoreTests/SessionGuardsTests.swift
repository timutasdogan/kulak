import XCTest
@testable import KulakCore

/// Tests for A3: the guards that stop a meeting on their own, the noise floor they
/// share with the silence guard, and the exact order RecordingSession.stop() has to
/// follow (tap before mic, writers closed before the drain). No audio hardware, no
/// model, no real timers — SessionGuards takes elapsed time as a parameter instead
/// of reading a clock, so a whole 4-hour meeting is a handful of calls.
final class SessionGuardsTests: XCTestCase {

    // MARK: - Max duration

    func testApproachingMaxDurationWarnsOnceInsideTheLeadWindow() {
        let guards = SessionGuards(configuration: .init(maxRecordingMinutes: 1,        // 60 s
                                                         maxDurationWarningLead: 10))    // warn inside the last 10 s
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 45, isSilent: false), [])
        let events = guards.evaluate(elapsedSeconds: 51, isSilent: false)   // 9 s remaining
        XCTAssertEqual(events, [.approachingMaxDuration(minutesLeft: 1)])
        // Never fires twice, even as more calls land inside the same window.
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 55, isSilent: false), [])
    }

    func testMaxDurationReachedFiresExactlyOnce() {
        let guards = SessionGuards(configuration: .init(maxRecordingMinutes: 1, maxDurationWarningLead: 10))
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 59, isSilent: false), [.approachingMaxDuration(minutesLeft: 1)])
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 61, isSilent: false), [.maxDurationReached])
        // The recording is presumably being stopped by now; a stray extra tick must
        // not ask the caller to stop it a second time.
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 66, isSilent: false), [])
    }

    func testMaxDurationDefaultsTo240Minutes() {
        let guards = SessionGuards(configuration: .init())
        XCTAssertEqual(guards.configuration.maxRecordingMinutes, 240)
        // 3 h 58 m: inside the 5 min warning window, nowhere near the limit itself.
        let events = guards.evaluate(elapsedSeconds: (3 * 60 + 58) * 60, isSilent: false)
        XCTAssertEqual(events, [.approachingMaxDuration(minutesLeft: 2)])
    }

    // MARK: - Silence

    func testSilenceWarnsAt10MinutesAndAutoStopsAt30() {
        let guards = SessionGuards(configuration: .init(maxRecordingMinutes: 240,
                                                         silenceWarnSeconds: 600,
                                                         silenceStopSeconds: 1800))
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 100, isSilent: true), [])
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 500, isSilent: true), [])   // 400 s of silence, not yet 600
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 705, isSilent: true), [.silence(seconds: 605)])
        // Latched: staying silent does not repeat the 10-minute notice.
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 1_000, isSilent: true), [])
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 1_905, isSilent: true), [.silenceTimeout])
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 2_000, isSilent: true), [])
    }

    func testSpeechResumingResetsTheSilenceClock() {
        let guards = SessionGuards(configuration: .init(silenceWarnSeconds: 10, silenceStopSeconds: 30))
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 0, isSilent: true), [])
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 11, isSilent: true), [.silence(seconds: 11)])
        // Someone speaks: the clock resets, so a short pause afterwards is not
        // mistaken for the same 10-minute silence that already fired. The new
        // silence clock starts at the first quiet tick after the speech, not at
        // the moment speech was heard.
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 12, isSilent: false), [])
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 20, isSilent: true), [])       // starts the new clock at 20
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 31, isSilent: true), [.silence(seconds: 11)])
    }

    func testMaxDurationAndSilenceAreIndependent() {
        let guards = SessionGuards(configuration: .init(maxRecordingMinutes: 240,
                                                         silenceWarnSeconds: 10,
                                                         silenceStopSeconds: 9_000))
        // Silent from the very start of a meeting still gets its own warning,
        // unaffected by an unrelated 4-hour cap nowhere near being hit.
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 0, isSilent: true), [])
        XCTAssertEqual(guards.evaluate(elapsedSeconds: 12, isSilent: true), [.silence(seconds: 12)])
    }

    func testResetClearsEveryLatch() {
        // A 60 s cap, a 5 s warning lead, and a 5 s silence warning: three separate
        // latches (the silence clock's start time, the silence-warned flag, and the
        // max-duration-warned flag), all exercised in one walk of the clock.
        let guards = SessionGuards(configuration: .init(maxRecordingMinutes: 1, maxDurationWarningLead: 5,
                                                         silenceWarnSeconds: 5, silenceStopSeconds: 3_600))
        func walk() -> [[SessionGuards.Event]] {
            [guards.evaluate(elapsedSeconds: 1, isSilent: true),    // starts the silence clock only
             guards.evaluate(elapsedSeconds: 10, isSilent: true),   // 9 s silent -> .silence
             guards.evaluate(elapsedSeconds: 56, isSilent: true)]   // 4 s left -> .approachingMaxDuration
        }
        XCTAssertEqual(walk(), [[], [.silence(seconds: 9)], [.approachingMaxDuration(minutesLeft: 1)]])

        guards.reset()

        // The exact same walk fires the exact same events again: every latch, not
        // just one, was cleared.
        XCTAssertEqual(walk(), [[], [.silence(seconds: 9)], [.approachingMaxDuration(minutesLeft: 1)]])
    }

    // MARK: - Noise floor tracker (shared logic with StreamingChunker's silence gate)

    func testNoiseFloorTrackerCallsALoudBufferSpeech() {
        let tracker = NoiseFloorTracker()
        XCTAssertFalse(tracker.isSpeech)
        tracker.ingest([Float](repeating: 0.4, count: 320))
        XCTAssertTrue(tracker.isSpeech)
    }

    func testNoiseFloorTrackerCallsAQuietBufferNotSpeech() {
        let tracker = NoiseFloorTracker()
        tracker.ingest([Float](repeating: 0.0001, count: 320))
        XCTAssertFalse(tracker.isSpeech)
    }

    func testNoiseFloorTrackerResetRestoresTheDefaultFloor() {
        let tracker = NoiseFloorTracker()
        tracker.ingest([Float](repeating: 0.4, count: 320))
        XCTAssertTrue(tracker.isSpeech)
        tracker.reset()
        XCTAssertFalse(tracker.isSpeech)
        // A buffer that was speech before a long loud stretch dragged the floor up
        // still reads as speech again right after reset.
        tracker.ingest([Float](repeating: 0.4, count: 320))
        XCTAssertTrue(tracker.isSpeech)
    }

    // MARK: - Stop ordering (RecordingSession.stop(), the actual 2026-09-03 fix)

    /// Fake recorders as plain closures: each one records its name into a shared,
    /// lock-protected log the moment it runs, so the test asserts the exact order
    /// stop() executes in without touching Core Audio, AVAudioEngine, or a real
    /// RecordingSession at all.
    private final class CallLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func append(_ s: String) { lock.lock(); entries.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }

    func testStopOrderIsTapThenMicThenWritersThenDrain() {
        let log = CallLog()
        let sequencer = RecordingSession.StopSequencer(
            stopTap: { log.append("tap") },
            stopMic: { log.append("mic") },
            closeWriters: { log.append("writers") },
            drain: { log.append("drain") })
        sequencer.run()
        XCTAssertEqual(log.all, ["tap", "mic", "writers", "drain"])
    }

    /// The 2026-09-03 mechanism specifically: the microphone stop call blocks (as it
    /// did for 4.4 h, waiting on the AirPods HFP → A2DP switch). Even with the mic
    /// call blocking, the tap must already have been asked to stop before the block,
    /// and the writers must not close until AFTER the (now-unblocked) mic returns.
    func testOrderHoldsEvenWhenTheMicStopBlocks() {
        let log = CallLog()
        let micUnblocked = XCTestExpectation(description: "mic stop is about to return")
        let sequencer = RecordingSession.StopSequencer(
            stopTap: { log.append("tap") },
            stopMic: {
                // Simulate the blocked HAL call: by the time it returns, tap must
                // already be in the log.
                Thread.sleep(forTimeInterval: 0.05)
                log.append("mic")
                micUnblocked.fulfill()
            },
            closeWriters: { log.append("writers") },
            drain: { log.append("drain") })
        sequencer.run()
        wait(for: [micUnblocked], timeout: 1)
        XCTAssertEqual(log.all, ["tap", "mic", "writers", "drain"])
    }

    func testWritersCloseBeforeDrainEvenWhenDrainIsSlow() {
        let log = CallLog()
        let sequencer = RecordingSession.StopSequencer(
            stopTap: { log.append("tap") },
            stopMic: { log.append("mic") },
            closeWriters: { log.append("writers") },
            drain: {
                // A slow drain (a live chunk still decoding) must never be able to
                // race ahead of the writer close that guarantees the WAV is safe.
                Thread.sleep(forTimeInterval: 0.05)
                log.append("drain")
            })
        sequencer.run()
        XCTAssertEqual(log.all, ["tap", "mic", "writers", "drain"])
        XCTAssertEqual(log.all.firstIndex(of: "writers")! < log.all.firstIndex(of: "drain")!, true)
        XCTAssertEqual(log.all.firstIndex(of: "tap")! < log.all.firstIndex(of: "mic")!, true)
    }
}
