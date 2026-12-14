import Foundation
import Accelerate

/// Decides where to cut a live audio stream into pieces worth sending to Whisper.
///
/// Cutting matters more than it sounds: Whisper is far more accurate on a chunk that
/// starts and ends in silence than on one that slices a word in half. So this
/// accumulates audio, tracks an adaptive noise floor, and emits a chunk when it sees
/// a real pause, falling back to a hard cut only if someone talks past `maxSeconds`.
///
/// This is deliberately a cheap energy gate rather than a neural VAD: it only chooses
/// cut points for the live preview. The final saved transcript comes from a second
/// pass over the whole recording using whisper.cpp's Silero VAD, where accuracy
/// actually matters.
public final class StreamingChunker: @unchecked Sendable {

    public struct Options: Sendable {
        /// Never emit a chunk shorter than this.
        public var minSeconds: Double
        /// Force a cut once a chunk reaches this length, pause or not.
        public var maxSeconds: Double
        /// A pause this long counts as a turn boundary.
        public var silenceSeconds: Double
        /// Frames of audio carried into the next chunk so a word split across the
        /// boundary still has context on both sides.
        public var overlapSeconds: Double
        /// How far above the running noise floor counts as speech.
        public var speechMargin: Float
        /// Drop a chunk entirely if it never rose above the floor.
        public var dropSilentChunks: Bool

        public init(minSeconds: Double = 4,
                    maxSeconds: Double = 24,
                    silenceSeconds: Double = 0.6,
                    overlapSeconds: Double = 0.25,
                    speechMargin: Float = 3.2,
                    dropSilentChunks: Bool = true) {
            self.minSeconds = minSeconds
            self.maxSeconds = maxSeconds
            self.silenceSeconds = silenceSeconds
            self.overlapSeconds = overlapSeconds
            self.speechMargin = speechMargin
            self.dropSilentChunks = dropSilentChunks
        }
    }

    public struct Chunk: Sendable {
        public let samples: [Float]
        /// Seconds from the start of the stream to the first sample of this chunk.
        public let startTime: TimeInterval
        public let containedSpeech: Bool
        public var duration: TimeInterval { Double(samples.count) / 16_000 }
    }

    private let options: Options
    private let sampleRate: Double
    private var buffer: [Float] = []
    private var absoluteStart: TimeInterval = 0
    private var totalConsumed: Int = 0

    private var noiseFloor: Float = 0.0015
    private var silentRun: Int = 0
    /// How far into `buffer` the window scan has already looked. Persisted across
    /// push() calls so audio is never analysed twice or skipped.
    private var analysedUpTo: Int = 0
    private var sawSpeech = false
    private let lock = NSLock()

    /// Analysis window. 20 ms is short enough to place a cut precisely.
    private let windowSize = 320

    public init(options: Options = Options(), sampleRate: Double = 16_000) {
        self.options = options
        self.sampleRate = sampleRate
    }

    public var bufferedSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(buffer.count) / sampleRate
    }

    /// Feed new audio. Returns any chunks that became ready.
    ///
    /// The scan is positional: chunk length is measured from the start of the buffer to
    /// the window currently under the cursor, never to the end of the buffer. Measuring
    /// to the end means a single large push (say ten seconds in one call) trips the
    /// max-length rule on its very first window and emits the whole ten seconds as one
    /// chunk, which is the opposite of what a length cap is for.
    public func push(_ samples: [Float]) -> [Chunk] {
        guard !samples.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        buffer.append(contentsOf: samples)

        var ready: [Chunk] = []
        var pos = analysedUpTo

        while pos + windowSize <= buffer.count {
            let rms = Self.rms(buffer, from: pos, count: windowSize)
            let isSpeech = rms > noiseFloor * options.speechMargin

            if isSpeech {
                sawSpeech = true
                silentRun = 0
            } else {
                silentRun += windowSize
                // Track the floor only during quiet, and only downward-biased, so a
                // long stretch of talking cannot drag the threshold up.
                noiseFloor = max(0.00005, noiseFloor * 0.995 + rms * 0.005)
            }

            // Length of the chunk we would emit if we cut right here.
            let candidateEnd = pos + windowSize
            let candidateSec = Double(candidateEnd) / sampleRate
            let silentSec = Double(silentRun) / sampleRate
            let cutOnPause = candidateSec >= options.minSeconds && silentSec >= options.silenceSeconds && sawSpeech
            let cutOnLength = candidateSec >= options.maxSeconds

            if cutOnPause || cutOnLength {
                // Cut at the end of the current window. On a pause that lands inside the
                // silence, so the tail of the last word is comfortably included.
                if let chunk = emit(upTo: candidateEnd) { ready.append(chunk) }
                pos = 0            // the buffer was trimmed; rescan whatever carried over
                continue
            }
            pos += windowSize
        }
        analysedUpTo = pos
        return ready
    }

    /// Emit whatever is left. Called when the meeting ends.
    public func flush() -> Chunk? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return nil }
        return emit(upTo: buffer.count, force: true)
    }

    public func reset() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        absoluteStart = 0
        totalConsumed = 0
        silentRun = 0
        sawSpeech = false
        noiseFloor = 0.0015
        analysedUpTo = 0
        lock.unlock()
    }

    private func emit(upTo cutPoint: Int, force: Bool = false) -> Chunk? {
        let end = min(max(0, cutPoint), buffer.count)
        guard end > 0 else { return nil }
        let payload = Array(buffer[0..<end])
        let hadSpeech = sawSpeech
        let start = absoluteStart

        // Carry a little audio forward so a clipped word is recoverable next chunk.
        let overlap = force ? 0 : min(Int(options.overlapSeconds * sampleRate), end)
        buffer.removeFirst(end - overlap)
        totalConsumed += end - overlap
        absoluteStart = Double(totalConsumed) / sampleRate
        silentRun = 0
        sawSpeech = false
        analysedUpTo = 0

        if options.dropSilentChunks && !hadSpeech { return nil }
        return Chunk(samples: payload, startTime: start, containedSpeech: hadSpeech)
    }

    /// Root mean square of a window, via Accelerate.
    static func rms(_ buffer: [Float], from: Int, count: Int) -> Float {
        guard from >= 0, count > 0, from + count <= buffer.count else { return 0 }
        var result: Float = 0
        buffer.withUnsafeBufferPointer { p in
            vDSP_rmsqv(p.baseAddress! + from, 1, &result, vDSP_Length(count))
        }
        return result
    }
}
