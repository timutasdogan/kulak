import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import OSLog
import os.lock

/// What the system-audio capture is doing, beyond "running" or "not running".
///
/// Every one of these was silent on 2026-09-03: the rate doubled, the file grew at 2x
/// for 4.4 hours, and the only signal the user had was a frozen clock. Nothing in
/// capture may fail quietly again, so each failure gets a case here and the session
/// forwards it to the UI.
public enum TapHealth: Sendable, Equatable {
    /// Capture is healthy at this source rate. Sent at start and whenever capture
    /// returns to health after a stall or a re-check.
    case ok(rate: Double)
    /// The source rate changed and the converter was rebuilt for the new one.
    case recalibrated(from: Double, to: Double)
    /// The IO proc has delivered nothing for 10 s while a browser that could be hosting
    /// the meeting is still running. Capture keeps trying; what the user sees is the
    /// session's decision, not the recorder's.
    case stalled
    /// The watchdog measured a source rate that disagrees with the configured one.
    /// `ratio` is seconds of audio produced per second of wall clock: 2.0 is the
    /// 2026-09-03 failure, 1.0 is healthy.
    case driftDetected(ratio: Double)
}

/// Captures the audio a set of processes is *playing*, without routing the user's
/// sound through a virtual device.
///
/// This uses Core Audio process taps (macOS 14.2+). The recipe is:
///   1. build a CATapDescription naming the processes we want,
///   2. AudioHardwareCreateProcessTap to get a tap object,
///   3. create a private aggregate device that lists the tap and is clocked by the
///      current default output device,
///   4. run an IO proc on that aggregate device and read the tap's input stream.
///
/// The tap is created unmuted, so the user keeps hearing the meeting normally.
public final class ProcessTapRecorder: @unchecked Sendable {

    public struct Configuration: Sendable {
        /// Core Audio process object IDs to capture. Empty means "everything except us".
        public var processObjectIDs: [AudioObjectID]
        /// Target sample rate handed to the callback. Whisper wants 16 kHz.
        public var targetSampleRate: Double
        /// Seconds of audio the ring buffer can hold before it starts dropping.
        public var bufferSeconds: Double
        /// Human label used for the tap and aggregate device names.
        public var label: String
        /// Permit an empty process list to mean "record everything on this Mac".
        /// Off by default and deliberately awkward to turn on: it is a diagnostic,
        /// never a recording mode.
        public var allowGlobalTap: Bool

        public init(processObjectIDs: [AudioObjectID],
                    targetSampleRate: Double = 16_000,
                    bufferSeconds: Double = 60,
                    label: String = "Kulak",
                    allowGlobalTap: Bool = false) {
            self.processObjectIDs = processObjectIDs
            self.targetSampleRate = targetSampleRate
            self.bufferSeconds = bufferSeconds
            self.label = label
            self.allowGlobalTap = allowGlobalTap
        }
    }

    private let log = Logger(subsystem: "com.timu.kulak", category: "ProcessTap")
    private let config: Configuration

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var targetFormat: AVAudioFormat?

    private let ring: FloatRingBuffer
    private let queue = DispatchQueue(label: "com.timu.kulak.processtap.io", qos: .userInitiated)
    /// Everything that touches the converter runs here: the 100 ms drain, the property
    /// listeners, and re-calibration. One serial queue means a device change can never
    /// rebuild the converter while a conversion is in flight.
    private let consumeQueue = DispatchQueue(label: "com.timu.kulak.processtap.consume", qos: .userInitiated)
    private static let consumeQueueKey = DispatchSpecificKey<ObjectIdentifier>()
    private var consumerSource: DispatchSourceTimer?

    /// Called on a background queue with 16 kHz mono float frames.
    public var onSamples: (@Sendable ([Float]) -> Void)?

    /// Called on the consumer queue whenever capture health changes: on start, on a rate
    /// change, on a stall and on drift. Never once per tick, so a caller can put every
    /// event straight in front of the user without filtering.
    ///
    /// The callback runs on the queue that owns the converter, so it must not block for
    /// long; calling `stop()` from it is safe and does not deadlock.
    public var onHealth: (@Sendable (TapHealth) -> Void)?

    public private(set) var isRunning = false
    /// Total 16 kHz frames delivered since start.
    public private(set) var framesDelivered: Int = 0
    /// Seconds of audio actually handed to the caller. Compared against wall clock this
    /// is the one number that would have exposed the 2026-09-03 runaway in the UI.
    public var capturedSeconds: Double {
        let rate = config.targetSampleRate > 0 ? config.targetSampleRate : 16_000
        return Double(framesDelivered) / rate
    }
    /// How often the source rate changed under us and the converter was rebuilt.
    /// Steady state is 0; one AirPods profile flip is 1.
    public private(set) var recalibrationCount: Int = 0
    /// How often the rate was re-measured, whether or not it had changed. A device
    /// event that turned out to be harmless still counts here.
    public private(set) var rateCheckCount: Int = 0
    /// Source rate measured over the last 5 s window, or nil before any audio arrived.
    /// Read from the snapshot, not from the watchdog: the watchdog is a struct with
    /// heap storage that belongs to the consumer queue alone.
    public var measuredSourceRate: Double? { snapshot.measuredRate }
    /// Seconds of audio delivered per second of wall clock over the last 5 s window.
    public var deliveredRatio: Double? { snapshot.deliveredRatio }
    /// Raw float values written by the IO proc. Divided by channel count and elapsed
    /// time this gives the ACTUAL source sample rate, which is the only way to be
    /// sure the reported format is telling the truth.
    public var rawFloatsReceived: Int { rawCounter.total }
    /// Frames dropped because the consumer fell behind. Should stay at 0.
    public var droppedFrames: Int { ring.overflowCount }
    /// What the tap object claims its format is. Often wrong once the tap is inside
    /// an aggregate device; kept for diagnostics.
    public private(set) var tapStreamDescription: AudioStreamBasicDescription?
    /// The format audio genuinely arrives in. This is the one that matters.
    public var captureFormat: AVAudioFormat? { sourceFormat }
    /// Every candidate answer to "what rate is this?", for diagnosing disagreements.
    public var formatDiagnostics: [String: Double] {
        var out: [String: Double] = [:]
        if let t = tapStreamDescription { out["tap.kAudioTapPropertyFormat"] = t.mSampleRate }
        if aggregateID != kAudioObjectUnknown {
            if let r = try? AudioDevices.nominalSampleRate(of: aggregateID) { out["aggregate.nominalSampleRate"] = r }
            let sa = AudioObject.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            let streams: [AudioObjectID] = (try? AudioObject.array(aggregateID, sa)) ?? []
            out["aggregate.inputStreamCount"] = Double(streams.count)
            for (i, st) in streams.enumerated() {
                if let v: AudioStreamBasicDescription = try? AudioObject.value(st, AudioObject.address(kAudioStreamPropertyVirtualFormat)) {
                    out["stream\(i).virtualFormat"] = v.mSampleRate
                }
                if let v: AudioStreamBasicDescription = try? AudioObject.value(st, AudioObject.address(kAudioStreamPropertyPhysicalFormat)) {
                    out["stream\(i).physicalFormat"] = v.mSampleRate
                }
            }
            if let d: AudioStreamBasicDescription = try? AudioObject.value(aggregateID, AudioObject.address(kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput)) {
                out["aggregate.streamFormat"] = d.mSampleRate
            }
        }
        if let o = try? AudioDevices.defaultOutputDeviceID(), let r = try? AudioDevices.nominalSampleRate(of: o) {
            out["defaultOutput.nominalSampleRate"] = r
        }
        return out
    }

    public init(configuration: Configuration) {
        self.config = configuration
        // Ring holds source-rate frames; size for the worst realistic case (96 kHz stereo).
        let cap = Int(configuration.bufferSeconds * 96_000 * 2)
        self.ring = FloatRingBuffer(capacity: cap)
        self.watchdog = RateWatchdog(configuredRate: 0,
                                     options: .init(targetSampleRate: configuration.targetSampleRate))
        consumeQueue.setSpecific(key: Self.consumeQueueKey, value: ObjectIdentifier(self))
    }

    deinit { try? stop() }

    // MARK: - Lifecycle

    public func start() throws {
        guard !isRunning else { return }
        framesDelivered = 0
        recalibrationCount = 0
        rateCheckCount = 0
        stallReported = false
        lastStallCheck = -.infinity
        rawCounter.reset()
        ring.reset()
        snapshot.reset()
        // systemUptime, not Date(): a clock that an NTP correction can step sideways
        // would let a five-second window measure a rate that never happened.
        startUptime = ProcessInfo.processInfo.systemUptime

        try createTap()
        try createAggregateDevice()
        // IO first, then measure, then build the converter: the format APIs cannot be
        // trusted here, so the true rate is derived from bytes that actually arrived.
        // Audio captured during calibration sits in the ring and is not lost.
        try startIO()
        try calibrateAndConfigureFormat()

        let rate = sourceFormat?.sampleRate ?? 0
        // Set before the listeners exist, so a device event that arrives in the same
        // millisecond as the last one we installed is acted on rather than dropped.
        isRunning = true
        onConsumeQueue {
            self.watchdog.reconfigure(rate: rate, atWallSeconds: self.nowSeconds)
            self.installListeners()
        }
        startConsumer()
        log.info("process tap running (tap=\(self.tapID), aggregate=\(self.aggregateID))")
        // Asynchronously, so every health event without exception arrives on the
        // consumer queue and a caller never has to reason about two threading rules.
        consumeQueue.async { [weak self] in
            guard let self else { return }
            self.onHealth?(.ok(rate: rate))
        }
    }

    public func stop() throws {
        guard isRunning || tapID != kAudioObjectUnknown || aggregateID != kAudioObjectUnknown else { return }
        // Cleared first so a listener block or a queued re-calibration that is already
        // in flight turns into a no-op instead of rebuilding a device we are destroying.
        isRunning = false

        consumerSource?.cancel()
        consumerSource = nil
        // Listener removal and the final flush both go through the consumer queue, so
        // they cannot interleave with a re-calibration that started a millisecond ago.
        onConsumeQueue {
            self.removeListeners()
            // Flush whatever is still queued so the tail of the meeting is not lost.
            self.drainOnce(flush: true)
        }

        if let ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        converter = nil
        releaseScratch()
        log.info("process tap stopped")
    }

    /// Seconds since `start()`, from a monotonic clock.
    private var nowSeconds: Double { ProcessInfo.processInfo.systemUptime - startUptime }

    /// Run `body` on the consumer queue, or inline when we are already on it.
    ///
    /// The inline case is not theoretical: a health callback runs on the consumer queue,
    /// and a caller that reacts to `.stalled` by calling `stop()` would otherwise
    /// deadlock on `sync`.
    @discardableResult
    private func onConsumeQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.consumeQueueKey) == ObjectIdentifier(self) {
            return body()
        }
        return consumeQueue.sync(execute: body)
    }

    // MARK: - Tap

    private func createTap() throws {
        let description: CATapDescription
        if config.processObjectIDs.isEmpty {
            // A global tap records EVERY application on the machine, so it is only ever
            // created when a caller asked for it explicitly (the `captest --global`
            // diagnostic). Nothing in the recording path constructs one: see
            // forActiveMeeting(), which refuses rather than falling back to this.
            guard config.allowGlobalTap else {
                throw AudioError.noMatchingProcess("any specific process (refusing to tap all system audio)")
            }
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        } else {
            description = CATapDescription(stereoMixdownOfProcesses: config.processObjectIDs)
        }
        description.name = "\(config.label) Tap"
        description.uuid = UUID()
        description.isPrivate = true          // only visible to this process
        description.muteBehavior = .unmuted    // the user keeps hearing the call

        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &id)
        if status != noErr {
            // The single most common cause here is the missing audio-capture grant.
            if status == kAudioHardwareIllegalOperationError || status == kAudioHardwareBadObjectError {
                throw AudioError.permissionDenied("system audio recording (Privacy & Security → Screen & System Audio Recording)")
            }
            throw AudioError.osStatus("AudioHardwareCreateProcessTap", status)
        }
        guard id != kAudioObjectUnknown else {
            throw AudioError.osStatus("AudioHardwareCreateProcessTap returned unknown object", kAudioHardwareBadObjectError)
        }
        tapID = id

        // Recorded for diagnostics only. It is NOT the format the IO proc receives:
        // the tap object reports its own rate, but once the tap is inside an aggregate
        // device the audio arrives at the aggregate's rate. On a Mac whose output is
        // running at 96 kHz, this says 48 kHz and the IO proc delivers 96 kHz, which
        // silently doubles every timestamp. The real format is read in configureFormat()
        // after the aggregate device exists.
        let asbd: AudioStreamBasicDescription = try AudioObject.value(
            tapID, AudioObject.address(kAudioTapPropertyFormat))
        tapStreamDescription = asbd
        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else { throw AudioError.tapFormatUnavailable }
    }

    /// Standard rates a Core Audio device will actually run at. A measurement is
    /// snapped to the nearest of these so a noisy sample does not yield 93134 Hz.
    private static let standardRates: [Double] = [
        8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100,
        48_000, 88_200, 96_000, 176_400, 192_000,
    ]

    /// Establish the true capture format.
    ///
    /// This is measured, not asked for, because on this platform the format APIs
    /// disagree with reality. With the default output running at 96 kHz, both
    /// `kAudioTapPropertyFormat` and the aggregate's stream virtual/physical format
    /// report 48 kHz while the IO proc delivers 96 kHz. Believing them makes every
    /// timestamp exactly half of what it should be and feeds Whisper audio at double
    /// speed, which wrecks accuracy silently rather than loudly.
    ///
    /// So: let the IO proc run briefly, divide the bytes that actually arrived by the
    /// elapsed time, and snap that to the nearest standard rate. The audio captured
    /// during calibration stays in the ring buffer and is converted normally once the
    /// consumer starts, so nothing is lost.
    ///
    /// Called again on every device or rate change. It measures a *delta* of the raw
    /// counter rather than its absolute value, so a re-calibration two hours in is as
    /// accurate as the one at start.
    private func calibrateAndConfigureFormat() throws {
        guard var asbd = tapStreamDescription else { throw AudioError.tapFormatUnavailable }
        let channels = Double(asbd.mChannelsPerFrame)
        guard channels > 0 else { throw AudioError.tapFormatUnavailable }

        let claimed = asbd.mSampleRate
        let nominal = (try? AudioDevices.nominalSampleRate(of: aggregateID)) ?? 0

        // Let audio flow for long enough that the measurement is stable.
        //
        // The clock starts at the first poll that actually saw new audio, not when this
        // function was entered. Between AudioDeviceStart and the first IO callback there
        // is dead time (the HAL starting the device, a Bluetooth link waking up), and
        // counting it drags the measurement down. Measured on 2026-09-04: a real 24,000
        // Hz AirPods stream measured 22,996 Hz that way, which snaps to 22,050 rather
        // than 24,000 and runs every timestamp 8.8% long. Ten minutes of drift in a two
        // hour meeting, from an arithmetic detail.
        let floatsAtStart = rawCounter.total
        var baseTime: Date?
        var baseFloats = 0
        var measured: Double = 0
        for _ in 0..<16 {
            Thread.sleep(forTimeInterval: 0.05)
            let floats = rawCounter.total
            guard let base = baseTime else {
                if floats > floatsAtStart {
                    baseTime = Date()
                    baseFloats = floats
                }
                continue
            }
            let elapsed = Date().timeIntervalSince(base)
            let delta = Double(floats - baseFloats)
            guard elapsed > 0.25, delta > 0 else { continue }
            measured = delta / channels / elapsed
            if elapsed >= 0.45 { break }
        }

        var chosen = claimed
        var reason = "tap-reported"

        if measured > 1_000 {
            let snapped = Self.standardRates.min(by: { abs($0 - measured) < abs($1 - measured) }) ?? measured
            // Only trust the measurement if it is close to a standard rate; a device
            // that stalled during calibration should not drag us somewhere silly.
            if abs(snapped - measured) / snapped < 0.12 {
                chosen = snapped
                reason = "measured"
            }
        }
        if reason == "tap-reported", nominal > 0 {
            // No usable measurement (silent, or the device had not started). The
            // aggregate's own nominal rate is still a better guess than the tap's.
            chosen = nominal
            reason = "aggregate-nominal"
        }

        calibration = Calibration(claimedRate: claimed,
                                  nominalRate: nominal,
                                  measuredRate: measured,
                                  chosenRate: chosen,
                                  source: reason)

        if chosen != claimed {
            log.notice("""
                capture rate corrected: tap claimed \(claimed, privacy: .public) Hz, \
                measured \(measured, privacy: .public) Hz, using \(chosen, privacy: .public) Hz (\(reason, privacy: .public))
                """)
        }

        // Rebuild the ASBD at the true rate. Byte layout does not depend on rate.
        asbd.mSampleRate = chosen
        guard let src = AVAudioFormat(streamDescription: &asbd) else { throw AudioError.tapFormatUnavailable }
        guard let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: config.targetSampleRate,
                                      channels: 1,
                                      interleaved: false) else { throw AudioError.tapFormatUnavailable }
        sourceFormat = src
        targetFormat = dst
        converter = AVAudioConverter(from: src, to: dst)
        converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        log.info("capture format: \(src.sampleRate, privacy: .public) Hz, \(src.channelCount, privacy: .public) ch, interleaved=\(src.isInterleaved)")
    }

    /// What each source said the rate was, and which one we believed.
    public struct Calibration: Sendable {
        public let claimedRate: Double
        public let nominalRate: Double
        public let measuredRate: Double
        public let chosenRate: Double
        public let source: String
    }
    public private(set) var calibration: Calibration?

    // MARK: - Aggregate device

    private func createAggregateDevice() throws {
        let outputID = try AudioDevices.defaultOutputDeviceID()
        let outputUID = try AudioDevices.uid(of: outputID)
        let tapUID = try AudioObject.string(tapID, AudioObject.address(kAudioTapPropertyUID))

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "\(config.label) Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID],
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUID,
                ],
            ],
        ]

        var id = AudioObjectID(kAudioObjectUnknown)
        try checkErr("AudioHardwareCreateAggregateDevice",
                     AudioHardwareCreateAggregateDevice(description as CFDictionary, &id))
        aggregateID = id
    }

    // MARK: - IO

    private func startIO() throws {
        // Channel count and interleaving come from the tap description and are reliable;
        // only the sample rate is not, and the IO proc does not care about the rate.
        guard let asbd = tapStreamDescription else { throw AudioError.tapFormatUnavailable }
        let channels = Int(asbd.mChannelsPerFrame)
        let isInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let ring = self.ring

        // Scratch space for de-interleaving, allocated once so the IO proc never mallocs.
        // Released first: startIO() runs again on every device rebuild, and a 256 KB
        // leak per AirPods reconnection would add up over a long meeting.
        releaseScratch()
        let scratchCapacity = 65_536
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
        scratch.initialize(repeating: 0, count: scratchCapacity)
        self.scratchBuffer = scratch
        self.scratchCapacity = scratchCapacity

        let counter = self.rawCounter
        let debugIO = ProcessInfo.processInfo.environment["KULAK_DEBUG_IO"] != nil
        let debugLog = self.log
        nonisolated(unsafe) var debugCallbacks = 0

        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) {
            _, inInputData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard abl.count > 0 else { return }

            if debugIO && debugCallbacks < 4 {
                debugCallbacks += 1
                var parts: [String] = []
                for i in 0..<abl.count {
                    parts.append("buf\(i)=\(abl[i].mNumberChannels)ch/\(abl[i].mDataByteSize)B")
                }
                fputs("[io] \(abl.count) buffers: \(parts.joined(separator: " "))\n", stderr)
            }
            _ = debugLog

            if isInterleaved || channels == 1 {
                guard let mData = abl[0].mData else { return }
                let frameCount = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
                guard frameCount > 0 else { return }
                ring.write(mData.assumingMemoryBound(to: Float.self), count: frameCount)
                counter.add(frameCount)
            } else {
                // Non-interleaved: one buffer per channel. Interleave into scratch so the
                // ring stays a single contiguous stream that AVAudioConverter can chew on.
                let framesPerChannel = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
                let total = framesPerChannel * channels
                guard total > 0, total <= scratchCapacity else { return }
                for ch in 0..<min(channels, abl.count) {
                    guard let src = abl[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    var i = 0
                    while i < framesPerChannel {
                        scratch[i * channels + ch] = src[i]
                        i += 1
                    }
                }
                ring.write(scratch, count: total)
                counter.add(total)
            }
        }
        guard status == noErr, let procID else {
            throw AudioError.osStatus("AudioDeviceCreateIOProcIDWithBlock", status)
        }
        ioProcID = procID
        try checkErr("AudioDeviceStart", AudioDeviceStart(aggregateID, procID))
    }

    private let rawCounter = RawFloatCounter()
    private var scratchBuffer: UnsafeMutablePointer<Float>?
    private var scratchCapacity: Int = 0

    /// The IO proc holds this pointer, so it is only ever freed while no IO proc is
    /// running: after AudioDeviceStop in stop(), or before a fresh startIO().
    private func releaseScratch() {
        guard let scratch = scratchBuffer else { return }
        scratch.deinitialize(count: scratchCapacity)
        scratch.deallocate()
        scratchBuffer = nil
        scratchCapacity = 0
    }

    // MARK: - Rate watchdog, device listeners, re-calibration

    /// Owned by the consumer queue. Never read from another thread: see `snapshot`.
    private var watchdog: RateWatchdog
    private let snapshot = TapMeasurementSnapshot()
    private var startUptime: Double = 0
    private var listeners: [(objectID: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []
    private var pendingReason: String?
    private var pendingRebuild = false
    private var recalibrationScheduled = false
    private var stallReported = false
    private var lastStallCheck: Double = -.infinity
    /// No audio at all for this long, with a browser still running, is a stall.
    /// A running Core Audio device delivers zero-filled buffers during silence, so this
    /// only fires when the device stopped calling us altogether.
    private static let stallSeconds: Double = 10

    /// Ask Core Audio to tell us when the ground moves.
    ///
    /// Four listeners, because no single one of them fires reliably for the case that
    /// broke the 2026-09-03 recording:
    ///   - the aggregate's nominal rate: the direct signal when it works;
    ///   - the aggregate's is-alive flag: the AirPods disappearing takes our device with it;
    ///   - the system's default output device: our aggregate is clocked by that device,
    ///     so when it changes the aggregate must be rebuilt around the same tap;
    ///   - the real output device's nominal rate: this is the one that actually flips
    ///     when AirPods move between HFP (24 kHz) and A2DP (48 kHz), and the aggregate
    ///     does not always report it.
    /// Everything they trigger is belt; the watchdog is braces.
    private func installListeners() {
        guard aggregateID != kAudioObjectUnknown else { return }

        addListener(aggregateID, kAudioDevicePropertyNominalSampleRate) { [weak self] in
            self?.scheduleRecalibration(reason: "capture device rate changed", rebuildAggregate: false)
        }
        addListener(aggregateID, kAudioDevicePropertyDeviceIsAlive) { [weak self] in
            guard let self else { return }
            let alive: UInt32 = (try? AudioObject.value(
                self.aggregateID, AudioObject.address(kAudioDevicePropertyDeviceIsAlive))) ?? 1
            self.scheduleRecalibration(reason: alive == 0 ? "capture device died" : "capture device changed",
                                       rebuildAggregate: alive == 0)
        }
        addListener(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            self?.scheduleRecalibration(reason: "default output device changed", rebuildAggregate: true)
        }
        if let output = try? AudioDevices.defaultOutputDeviceID() {
            addListener(output, kAudioDevicePropertyNominalSampleRate) { [weak self] in
                self?.scheduleRecalibration(reason: "output device rate changed", rebuildAggregate: false)
            }
        }
    }

    private func addListener(_ objectID: AudioObjectID,
                             _ selector: AudioObjectPropertySelector,
                             _ handler: @escaping () -> Void) {
        var address = AudioObject.address(selector)
        // The block runs on the consumer queue, so everything it touches is already
        // serialised against conversion.
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, consumeQueue, block)
        guard status == noErr else {
            // Not fatal: the watchdog still catches the change within ten seconds.
            log.error("could not watch \(AudioObject.fourCC(selector), privacy: .public) on object \(objectID): \(AudioError.describe(status), privacy: .public)")
            return
        }
        listeners.append((objectID, address, block))
    }

    private func removeListeners() {
        for listener in listeners {
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.objectID, &address, consumeQueue, listener.block)
        }
        listeners.removeAll()
    }

    /// Coalesce device events. Switching output device fires several properties within
    /// a few milliseconds and the HAL needs a moment to settle, so the work is debounced
    /// rather than run four times against a half-built device.
    private func scheduleRecalibration(reason: String, rebuildAggregate: Bool) {
        guard isRunning else { return }
        pendingReason = reason
        pendingRebuild = pendingRebuild || rebuildAggregate
        guard !recalibrationScheduled else { return }
        recalibrationScheduled = true
        consumeQueue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
            guard let self else { return }
            self.recalibrationScheduled = false
            let reason = self.pendingReason ?? "device event"
            let rebuild = self.pendingRebuild
            self.pendingReason = nil
            self.pendingRebuild = false
            self.performRecalibration(reason: reason, rebuildAggregate: rebuild)
        }
    }

    /// Re-measure the source rate and rebuild the converter around it. Consumer queue only.
    private func performRecalibration(reason: String, rebuildAggregate: Bool) {
        guard isRunning else { return }
        let old = sourceFormat?.sampleRate ?? 0

        // Everything already in the ring was captured at the OLD rate, so it is
        // converted before anything is rebuilt. Mixing two rates inside one convert call
        // is how you get audio that is half right and half a chipmunk.
        drainOnce(flush: true)

        if rebuildAggregate {
            do {
                try rebuildAggregateDevice()
            } catch {
                log.error("could not rebuild the capture device after \(reason, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return
            }
        }

        do {
            try calibrateAndConfigureFormat()
        } catch {
            log.error("could not re-measure the capture rate after \(reason, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }

        let new = sourceFormat?.sampleRate ?? 0
        rateCheckCount += 1
        watchdog.reconfigure(rate: new, atWallSeconds: nowSeconds)
        snapshot.update(measuredRate: nil, deliveredRatio: nil)

        if new != old {
            recalibrationCount += 1
            log.notice("capture rate changed: \(old, privacy: .public) Hz → \(new, privacy: .public) Hz (\(reason, privacy: .public))")
            onHealth?(.recalibrated(from: old, to: new))
        } else {
            log.notice("capture rate re-checked: \(new, privacy: .public) Hz unchanged (\(reason, privacy: .public))")
            onHealth?(.ok(rate: new))
        }
    }

    /// Destroy and recreate the aggregate device around the same tap.
    ///
    /// Needed when the default output device changed: the aggregate is clocked by that
    /// device and lists it as its main sub-device, so once it is gone the aggregate is
    /// pointing at nothing. The tap itself survives, which is why the process list does
    /// not have to be rebuilt and the user never loses the meeting.
    private func rebuildAggregateDevice() throws {
        removeListeners()
        if let ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        try createAggregateDevice()
        try startIO()
        installListeners()
        log.notice("capture device rebuilt around the new default output")
    }

    // MARK: - Consumer

    private func startConsumer() {
        let timer = DispatchSource.makeTimerSource(queue: consumeQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.consumerTick() }
        timer.resume()
        consumerSource = timer
    }

    private func consumerTick() {
        guard isRunning else { return }
        drainOnce(flush: false)
        checkHealth()
    }

    /// One tick of watching. Drain first, so the frame count this judges is current.
    private func checkHealth() {
        guard isRunning, let sourceFormat else { return }
        let now = nowSeconds
        let verdict = watchdog.observe(rawFloatsReceived: rawCounter.total,
                                       channels: Int(sourceFormat.channelCount),
                                       wallSeconds: now,
                                       framesDelivered: framesDelivered)
        snapshot.update(measuredRate: watchdog.measuredRate, deliveredRatio: watchdog.deliveredRatio)

        if watchdog.secondsSinceData >= Self.stallSeconds {
            // Rate-limited because the answer needs a HAL round trip, and a machine
            // with no browser open would otherwise pay for it ten times a second.
            if !stallReported, now - lastStallCheck >= Self.stallSeconds {
                lastStallCheck = now
                if Self.meetingHostIsRunning(), Self.meetingHostIsPlayingAudio() {
                    stallReported = true
                    log.error("capture stalled: no audio for \(self.watchdog.secondsSinceData, privacy: .public) s while a browser is still running")
                    // Deliberately does not stop: the meeting may still be there, and
                    // what the user sees is the session's decision, not ours.
                    onHealth?(.stalled)
                }
            }
        } else if stallReported {
            stallReported = false
            log.notice("capture recovered after a stall")
            onHealth?(.ok(rate: sourceFormat.sampleRate))
        }

        guard case .drift(let measured) = verdict else { return }
        // Belt and braces: the listeners did not fire, or fired and were ignored by a
        // device that lies about its rate. The ratio is the number that matters to a
        // human: seconds of audio per second of meeting.
        let ratio = watchdog.deliveredRatio ?? (measured / max(sourceFormat.sampleRate, 1))
        log.notice("""
            capture rate drift: measured \(measured, privacy: .public) Hz against \
            configured \(sourceFormat.sampleRate, privacy: .public) Hz, \
            delivering \(ratio, privacy: .public)x wall clock
            """)
        onHealth?(.driftDetected(ratio: ratio))
        performRecalibration(reason: "drift watchdog", rebuildAggregate: false)
    }

    private func drainOnce(flush: Bool) {
        guard let converter, let sourceFormat, let targetFormat else { return }
        let channels = Int(sourceFormat.channelCount)

        while true {
            // Work in whole frames so we never split an interleaved frame in half.
            let availableFrames = ring.count / channels
            let chunkFrames = flush ? availableFrames : min(availableFrames, Int(sourceFormat.sampleRate)) // <= 1s
            guard chunkFrames > 0 else { return }

            let interleaved = ring.read(max: chunkFrames * channels)
            guard !interleaved.isEmpty else { return }
            let frames = interleaved.count / channels
            guard frames > 0 else { return }

            guard let inBuf = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
            inBuf.frameLength = AVAudioFrameCount(frames)

            if sourceFormat.isInterleaved {
                guard let dst = inBuf.floatChannelData?[0] else { return }
                interleaved.withUnsafeBufferPointer { src in
                    dst.update(from: src.baseAddress!, count: interleaved.count)
                }
            } else {
                guard let planes = inBuf.floatChannelData else { return }
                interleaved.withUnsafeBufferPointer { src in
                    for ch in 0..<channels {
                        var i = 0
                        while i < frames {
                            planes[ch][i] = src[i * channels + ch]
                            i += 1
                        }
                    }
                }
            }

            let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
            let outCapacity = AVAudioFrameCount(Double(frames) * ratio) + 1024
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var supplied = false
            var conversionError: NSError?
            let status = converter.convert(to: outBuf, error: &conversionError) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return inBuf
            }

            if status == .error {
                log.error("conversion failed: \(conversionError?.localizedDescription ?? "unknown")")
                return
            }
            let outFrames = Int(outBuf.frameLength)
            if outFrames > 0, let ptr = outBuf.floatChannelData?[0] {
                let samples = Array(UnsafeBufferPointer(start: ptr, count: outFrames))
                framesDelivered += outFrames
                onSamples?(samples)
            }

            if !flush { return }   // one chunk per tick unless we are flushing at stop
        }
    }
}

// MARK: - Convenience construction

extension ProcessTapRecorder {

    /// Bundle-ID fragments for the browsers and desktop clients that can host a Google Meet.
    /// Browsers fan out into helper processes, so we match on fragments and take every hit.
    public static let meetingHostBundleFragments = [
        "com.google.chrome",
        "com.google.meet",
        "company.thebrowser.browser",   // Arc
        "company.thebrowser.dia",       // Dia
        "com.apple.safari",
        "com.apple.webkit",
        "org.mozilla.firefox",
        "com.microsoft.edgemac",
        "com.brave.browser",
        "com.vivaldi.vivaldi",
        "com.operasoftware.opera",
        "com.electron.meet",
    ]

    /// Build a recorder targeting every browser process that could be hosting the call.
    ///
    /// Deliberately does NOT narrow to processes flagged `kAudioProcessPropertyIsRunningOutput`.
    /// That flag is not a reliable pointer at the object actually emitting PCM: with
    /// Chrome playing a meeting, the two helpers reporting `IsRunningOutput = true`
    /// produced a tap of pure silence, while tapping the whole set of Chrome processes
    /// produced the audio. Filtering on it silently recorded 50 seconds of nothing.
    ///
    /// Tapping every browser process means other tabs are captured too. For a meeting
    /// recorder that is the safer error: a stray YouTube tab in the transcript is a
    /// nuisance, an empty transcript is a lost meeting.
    /// Whether this app is allowed to capture system audio.
    public enum SystemAudioPermission: Sendable, Equatable {
        case granted
        case denied
        /// Could not tell, with the reason. Treated as "probably fine" by the UI,
        /// because nagging about a permission the user already gave is worse than
        /// staying quiet and failing loudly at record time.
        case undetermined(String)
    }

    /// Ask whether we may tap system audio, without needing anything to be playing.
    ///
    /// The obvious check, "start a tap and see if frames arrive", is wrong: a process
    /// tap on a silent process delivers nothing, so that test reports failure whenever
    /// the meeting happens to be quiet, or nothing is playing at all. It conflates
    /// "not permitted" with "nobody is talking", and told the user to fix a permission
    /// that was already granted.
    ///
    /// Creating and immediately destroying a tap is the real question: that is the call
    /// the permission actually gates.
    public static func systemAudioPermission() -> SystemAudioPermission {
        let processes = (try? AudioProcesses.all()) ?? []
        guard let target = processes.first else {
            return .undetermined("Core Audio reported no processes to test against")
        }

        let description = CATapDescription(monoMixdownOfProcesses: [target.objectID])
        description.name = "Kulak permission check"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &id)

        if status == noErr, id != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(id)
            return .granted
        }
        if status == kAudioHardwareIllegalOperationError || status == kAudioHardwareBadObjectError {
            return .denied
        }
        return .undetermined(AudioError.describe(status))
    }

    /// Is a browser that could host a meeting currently running? Separate question from
    /// permission, and not an error condition.
    public static func meetingHostIsRunning() -> Bool {
        ((try? AudioProcesses.matching(bundleFragments: meetingHostBundleFragments)) ?? []).isEmpty == false
    }

    /// Is such a browser actually emitting audio right now?
    ///
    /// This exists because of a measurement, not a theory: `kulak captest --seconds 12`
    /// on 2026-09-04, with a browser open and no media playing, delivered 0 raw floats
    /// in 12.7 seconds. A process tap on an idle process delivers *nothing*, not
    /// silence. So "no audio for 10 s while a browser is running" is equally the
    /// signature of an ordinary quiet stretch in a meeting, and reporting that as a
    /// stall would teach the user to ignore the one signal that matters.
    ///
    /// `kAudioProcessPropertyIsRunningOutput` is not trustworthy for *choosing* which
    /// processes to tap (it flags helper processes that emit pure silence, which is why
    /// forActiveMeeting deliberately ignores it), but it is a sound answer to the much
    /// weaker question asked here: is anybody playing anything at all?
    public static func meetingHostIsPlayingAudio() -> Bool {
        let hosts = (try? AudioProcesses.matching(bundleFragments: meetingHostBundleFragments)) ?? []
        return hosts.contains(where: \.isRunningOutput)
    }

    public static func forActiveMeeting(label: String = "Kulak",
                                        targetSampleRate: Double = 16_000) throws -> ProcessTapRecorder {
        let candidates = try AudioProcesses.matching(bundleFragments: meetingHostBundleFragments)

        // Refuse to record if no browser is running.
        //
        // An empty process list means a GLOBAL tap, which captures every application
        // on the machine. Verified in testing: a global tap picked up speech from
        // unrelated apps that had nothing to do with any meeting. Silently recording
        // the user's whole audio output because their browser happened to be closed is
        // not an acceptable failure mode, so this stops instead.
        guard !candidates.isEmpty else {
            throw AudioError.noMatchingProcess("a browser that could be hosting a meeting")
        }

        return ProcessTapRecorder(configuration: .init(processObjectIDs: candidates.map(\.objectID),
                                                       targetSampleRate: targetSampleRate,
                                                       label: label))
    }
}

/// Lock-protected copy of what the watchdog last measured, so `kulak captest`, the UI
/// or a test can read the numbers from any thread. The watchdog itself is a struct
/// holding an array and belongs to the consumer queue alone; reading it from another
/// thread would be a data race on heap storage, not just a stale number.
final class TapMeasurementSnapshot: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var storedMeasuredRate: Double = 0
    private var storedDeliveredRatio: Double = -1

    func update(measuredRate: Double?, deliveredRatio: Double?) {
        os_unfair_lock_lock(&lock)
        storedMeasuredRate = measuredRate ?? 0
        storedDeliveredRatio = deliveredRatio ?? -1
        os_unfair_lock_unlock(&lock)
    }

    func reset() { update(measuredRate: nil, deliveredRatio: nil) }

    var measuredRate: Double? {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return storedMeasuredRate > 0 ? storedMeasuredRate : nil
    }

    var deliveredRatio: Double? {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return storedDeliveredRatio >= 0 ? storedDeliveredRatio : nil
    }
}

/// Tiny lock-protected counter the IO proc can bump without capturing self.
final class RawFloatCounter: @unchecked Sendable {
    private var value = 0
    private var lock = os_unfair_lock_s()
    func add(_ n: Int) {
        os_unfair_lock_lock(&lock); value += n; os_unfair_lock_unlock(&lock)
    }
    var total: Int {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return value
    }
    func reset() { os_unfair_lock_lock(&lock); value = 0; os_unfair_lock_unlock(&lock) }
}
