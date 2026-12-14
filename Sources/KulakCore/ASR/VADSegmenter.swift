import Foundation
import CWhisper
import OSLog

/// Standalone Silero voice activity detection, used to find speech regions before
/// deciding how to transcribe them.
///
/// This is separate from the VAD that runs inside `whisper_full`, because we need the
/// speech boundaries *before* decoding in order to cut a multilingual recording into
/// pieces that can each be language-detected on their own.
public final class VADSegmenter: @unchecked Sendable {

    public struct Region: Sendable, Equatable {
        public let start: TimeInterval
        public let end: TimeInterval
        public var duration: TimeInterval { max(0, end - start) }
    }

    public struct Options: Sendable {
        public var threshold: Float
        public var minSpeechMs: Int
        public var minSilenceMs: Int
        public var maxSpeechSeconds: Float
        public var speechPadMs: Int

        public init(threshold: Float = 0.35,
                    minSpeechMs: Int = 200,
                    minSilenceMs: Int = 350,
                    maxSpeechSeconds: Float = 28,
                    speechPadMs: Int = 400) {
            self.threshold = threshold
            self.minSpeechMs = minSpeechMs
            self.minSilenceMs = minSilenceMs
            self.maxSpeechSeconds = maxSpeechSeconds
            self.speechPadMs = speechPadMs
        }
    }

    private let log = Logger(subsystem: "com.timu.kulak", category: "VAD")
    private var ctx: OpaquePointer?
    private let lock = NSLock()

    /// - Parameter useGPU: leave false. The Silero graph does not schedule onto Metal
    ///   (`pre-allocated tensor in a buffer that cannot run the operation`) and aborts
    ///   the process. The model is under a megabyte, so the CPU path costs nothing.
    public init?(modelPath: String, useGPU: Bool = false) {
        guard FileManager.default.fileExists(atPath: modelPath) else { return nil }
        var params = whisper_vad_default_context_params()
        params.n_threads = Int32(max(2, ProcessInfo.processInfo.activeProcessorCount - 2))
        params.use_gpu = useGPU
        guard let c = whisper_vad_init_from_file_with_params(modelPath, params) else { return nil }
        ctx = c
    }

    deinit {
        if let ctx { whisper_vad_free(ctx) }
    }

    /// Speech regions in 16 kHz mono audio, with quiet passages rescued.
    ///
    /// Silero thresholds on absolute level, so a participant who is much quieter than
    /// the rest of the call is simply not heard: on the trilingual fixture, two turns
    /// sitting around 0.001 RMS while the others sat near 0.05 produced no regions at
    /// any threshold from 0.35 down to 0.10, and were dropped from the transcript
    /// entirely. Whisper itself handles those clips fine, so the loss is avoidable.
    ///
    /// After the first pass, any long gap that still contains signal is re-examined with
    /// the gain brought up to a normal level, and whatever that finds is merged in.
    public func regions(in samples: [Float],
                        options: Options = Options(),
                        rescueQuietGaps: Bool = true) -> [Region] {
        var found = rawRegions(in: samples, options: options)
        guard rescueQuietGaps else { return found }

        let sampleRate = 16_000.0
        let totalDuration = Double(samples.count) / sampleRate
        let minGap = 4.0            // shorter than this is a pause, not a lost turn

        let silenceFloor: Float = 0.0002 // below this there is genuinely nothing there

        // Gaps, including before the first region and after the last.
        var gaps: [(Double, Double)] = []
        var cursor = 0.0
        for region in found.sorted(by: { $0.start < $1.start }) {
            if region.start - cursor >= minGap { gaps.append((cursor, region.start)) }
            cursor = max(cursor, region.end)
        }
        if totalDuration - cursor >= minGap { gaps.append((cursor, totalDuration)) }

        for (start, end) in gaps {
            let from = max(0, Int(start * sampleRate))
            let to = min(samples.count, Int(end * sampleRate))
            guard to - from > Int(sampleRate) else { continue }
            let slice = Array(samples[from..<to])

            // Do NOT gate on the peak of the whole gap. A gap butts up against the
            // regions either side of it, so a single loud transient bleeding in from a
            // neighbour makes the peak 1.0 and hides a genuinely quiet turn behind it.
            // Only skip a gap that is digitally silent throughout.
            var sumSquares: Double = 0
            for s in slice { sumSquares += Double(s) * Double(s) }
            let rms = Float((sumSquares / Double(slice.count)).squareRoot())
            guard rms > silenceFloor else { continue }

            let rescued = rawRegions(in: Self.applyBlockGain(slice), options: options)
            guard !rescued.isEmpty else { continue }

            log.info("rescued \(rescued.count, privacy: .public) region(s) from the \((end - start), privacy: .public)s gap at \(start, privacy: .public)s")
            found.append(contentsOf: rescued.map {
                Region(start: $0.start + start, end: $0.end + start)
            })
        }

        // Merge anything that now overlaps, and keep the list ordered.
        let sorted = found.sorted { $0.start < $1.start }
        var merged: [Region] = []
        for region in sorted {
            if let last = merged.last, region.start <= last.end + 0.05 {
                merged[merged.count - 1] = Region(start: last.start, end: max(last.end, region.end))
            } else {
                merged.append(region)
            }
        }
        return merged
    }

    /// Block-wise automatic gain, used only to make audio legible to the VAD.
    ///
    /// Silero decides on absolute level, so a passage 30 times quieter than the rest of
    /// the call is inaudible to it no matter how the threshold is set. This levels the
    /// signal in half-second blocks, smoothing the gain across neighbours so the result
    /// does not pump, and only ever boosts: attenuating loud speech would trade one
    /// missed speaker for another.
    ///
    /// The gained copy is never transcribed. Whisper sees the original audio; this only
    /// decides *where* to look.
    static func applyBlockGain(_ samples: [Float],
                               blockSize: Int = 8_000,
                               target: Float = 0.28,
                               maxGain: Float = 60) -> [Float] {
        guard samples.count > blockSize else {
            var peak: Float = 0
            for s in samples { peak = max(peak, abs(s)) }
            guard peak > 1e-6 else { return samples }
            let g = min(maxGain, max(1, target / peak))
            return samples.map { $0 * g }
        }

        let blockCount = (samples.count + blockSize - 1) / blockSize
        var gains = [Float](repeating: 1, count: blockCount)
        for b in 0..<blockCount {
            let lo = b * blockSize
            let hi = min(samples.count, lo + blockSize)
            var peak: Float = 0
            for i in lo..<hi { peak = max(peak, abs(samples[i])) }
            gains[b] = peak > 1e-6 ? min(maxGain, max(1, target / peak)) : 1
        }

        // Smooth over five blocks so the gain does not jump between adjacent words.
        var smoothed = gains
        for b in 0..<blockCount {
            let lo = max(0, b - 2), hi = min(blockCount - 1, b + 2)
            var total: Float = 0
            for i in lo...hi { total += gains[i] }
            smoothed[b] = total / Float(hi - lo + 1)
        }

        var out = [Float](repeating: 0, count: samples.count)
        for i in samples.indices {
            // Linear interpolation between block centres, again to avoid steps.
            let position = Float(i) / Float(blockSize) - 0.5
            let lower = Int(floor(position))
            let frac = position - Float(lower)
            let a = smoothed[min(blockCount - 1, max(0, lower))]
            let b = smoothed[min(blockCount - 1, max(0, lower + 1))]
            let g = a + (b - a) * max(0, min(1, frac))
            out[i] = max(-1, min(1, samples[i] * g))
        }
        return out
    }

    /// One raw Silero pass, no rescue.
    private func rawRegions(in samples: [Float], options: Options) -> [Region] {
        guard !samples.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let ctx else { return [] }

        var params = whisper_vad_default_params()
        params.threshold = options.threshold
        params.min_speech_duration_ms = Int32(options.minSpeechMs)
        params.min_silence_duration_ms = Int32(options.minSilenceMs)
        params.max_speech_duration_s = options.maxSpeechSeconds
        params.speech_pad_ms = Int32(options.speechPadMs)
        params.samples_overlap = 0.15

        guard let segments = samples.withUnsafeBufferPointer({ buffer in
            whisper_vad_segments_from_samples(ctx, params, buffer.baseAddress, Int32(buffer.count))
        }) else { return [] }
        defer { whisper_vad_free_segments(segments) }

        let count = whisper_vad_segments_n_segments(segments)
        guard count > 0 else { return [] }

        var out: [Region] = []
        out.reserveCapacity(Int(count))
        for i in 0..<count {
            // These are CENTISECONDS despite being floats and despite the header saying
            // nothing about units. Verified against clips of known length: a 4.92 s clip
            // reports 40 -> 418, and a 16.8 s clip reports 235 -> 1477. Reading them as
            // seconds makes every region a hundred times too long, which silently turns
            // the whole recording into one chunk.
            let t0 = TimeInterval(whisper_vad_segments_get_segment_t0(segments, i)) / 100.0
            let t1 = TimeInterval(whisper_vad_segments_get_segment_t1(segments, i)) / 100.0
            guard t1 > t0 else { continue }
            out.append(Region(start: t0, end: t1))
        }
        return out
    }

    /// Group speech regions into decode-sized chunks.
    ///
    /// Two competing pressures. Whisper detects one language per call, so chunks must
    /// be small enough to follow a conversation that switches language. But language
    /// detection on a two second fragment is unreliable, and short chunks lose the
    /// context that makes Whisper accurate. So: prefer to break at the longest
    /// available silence, keep chunks between `minSeconds` and `maxSeconds`, and never
    /// break in the middle of a speech region.
    public static func groupIntoChunks(_ regions: [Region],
                                       minSeconds: TimeInterval = 6,
                                       maxSeconds: TimeInterval = 25,
                                       breakOnSilence: TimeInterval = 0.7) -> [Region] {
        guard !regions.isEmpty else { return [] }
        var chunks: [Region] = []
        var start = regions[0].start
        var end = regions[0].end

        for region in regions.dropFirst() {
            let gap = region.start - end
            let lengthIfExtended = region.end - start

            let mustBreak = lengthIfExtended > maxSeconds
            let goodToBreak = gap >= breakOnSilence && (end - start) >= minSeconds

            if mustBreak || goodToBreak {
                chunks.append(Region(start: start, end: end))
                start = region.start
                end = region.end
            } else {
                end = region.end
            }
        }
        chunks.append(Region(start: start, end: end))
        return chunks
    }
}
