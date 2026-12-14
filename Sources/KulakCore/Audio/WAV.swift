import Foundation
import AVFoundation

/// Minimal WAV reader/writer for 16 kHz mono float audio.
///
/// We keep our own rather than leaning on ExtAudioFile because the shapes we need
/// are narrow (mono float in, 16-bit PCM out) and having a pure-Swift path makes
/// the whole pipeline testable without touching audio hardware.
public enum WAV {

    public struct Audio: Sendable {
        public let samples: [Float]
        public let sampleRate: Double
        public var duration: TimeInterval { sampleRate > 0 ? Double(samples.count) / sampleRate : 0 }
        public init(samples: [Float], sampleRate: Double) {
            self.samples = samples
            self.sampleRate = sampleRate
        }
    }

    public enum WAVError: LocalizedError {
        case notRIFF, unsupportedFormat(String), truncated, noDataChunk
        public var errorDescription: String? {
            switch self {
            case .notRIFF: return "Not a RIFF/WAVE file."
            case .unsupportedFormat(let s): return "Unsupported WAV format: \(s)"
            case .truncated: return "WAV file is truncated."
            case .noDataChunk: return "WAV file has no data chunk."
            }
        }
    }

    // MARK: - Write

    /// Write mono float samples as 16-bit PCM WAV. Samples are clamped, not normalised,
    /// so levels stay comparable across recordings.
    public static func write(samples: [Float], sampleRate: Double, to url: URL) throws {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataBytes = samples.count * 2

        var out = Data(capacity: 44 + dataBytes)
        func append<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func appendASCII(_ s: String) { out.append(contentsOf: Array(s.utf8)) }

        appendASCII("RIFF")
        append(UInt32(36 + dataBytes))
        appendASCII("WAVE")
        appendASCII("fmt ")
        append(UInt32(16))            // PCM chunk size
        append(UInt16(1))             // format = PCM
        append(channels)
        append(UInt32(sampleRate))
        append(byteRate)
        append(blockAlign)
        append(bitsPerSample)
        appendASCII("data")
        append(UInt32(dataBytes))

        out.reserveCapacity(out.count + dataBytes)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let i = Int16(clamped * 32767.0)
            append(i)
        }

        try out.write(to: url, options: .atomic)
    }

    // MARK: - Read

    /// Read a WAV file into mono float samples. Handles 16/24/32-bit PCM and 32-bit float,
    /// downmixes multi-channel to mono, and does not resample (see `resample`).
    public static func read(_ url: URL) throws -> Audio {
        let data = try Data(contentsOf: url)
        guard data.count >= 12 else { throw WAVError.truncated }

        func ascii(_ offset: Int) -> String {
            String(decoding: data[offset..<offset+4], as: UTF8.self)
        }
        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { raw in
                var v: UInt32 = 0
                withUnsafeMutableBytes(of: &v) { $0.copyBytes(from: UnsafeRawBufferPointer(rebasing: raw[offset..<offset+4])) }
                return UInt32(littleEndian: v)
            }
        }
        func u16(_ offset: Int) -> UInt16 {
            data.withUnsafeBytes { raw in
                var v: UInt16 = 0
                withUnsafeMutableBytes(of: &v) { $0.copyBytes(from: UnsafeRawBufferPointer(rebasing: raw[offset..<offset+2])) }
                return UInt16(littleEndian: v)
            }
        }

        guard ascii(0) == "RIFF", ascii(8) == "WAVE" else { throw WAVError.notRIFF }

        var offset = 12
        var format: UInt16 = 0
        var channels: UInt16 = 1
        var sampleRate: UInt32 = 16_000
        var bits: UInt16 = 16
        var dataRange: Range<Int>? = nil

        while offset + 8 <= data.count {
            let id = ascii(offset)
            let size = Int(u32(offset + 4))
            let body = offset + 8
            if id == "fmt " {
                guard body + 16 <= data.count else { throw WAVError.truncated }
                format = u16(body)
                channels = max(1, u16(body + 2))
                sampleRate = u32(body + 4)
                bits = u16(body + 14)
                if format == 0xFFFE, body + 26 <= data.count {   // WAVE_FORMAT_EXTENSIBLE
                    format = u16(body + 24)
                }
            } else if id == "data" {
                let end = min(data.count, body + size)
                dataRange = body..<end
                if size > 0 { break }
            }
            offset = body + size + (size % 2)   // chunks are word aligned
        }

        guard let dataRange, !dataRange.isEmpty else { throw WAVError.noDataChunk }
        let bytes = data.subdata(in: dataRange)
        let ch = Int(channels)
        var mono: [Float] = []

        switch (format, bits) {
        case (1, 16):
            let n = bytes.count / 2
            mono.reserveCapacity(n / ch)
            bytes.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Int16.self)
                var i = 0
                while i + ch <= n {
                    var acc: Float = 0
                    for c in 0..<ch { acc += Float(Int16(littleEndian: p[i + c])) / 32768.0 }
                    mono.append(acc / Float(ch))
                    i += ch
                }
            }
        case (1, 32):
            let n = bytes.count / 4
            mono.reserveCapacity(n / ch)
            bytes.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Int32.self)
                var i = 0
                while i + ch <= n {
                    var acc: Float = 0
                    for c in 0..<ch { acc += Float(Int32(littleEndian: p[i + c])) / 2147483648.0 }
                    mono.append(acc / Float(ch))
                    i += ch
                }
            }
        case (1, 24):
            let stride = 3
            let n = bytes.count / stride
            mono.reserveCapacity(n / ch)
            let arr = [UInt8](bytes)
            var i = 0
            while i + ch <= n {
                var acc: Float = 0
                for c in 0..<ch {
                    let b = (i + c) * stride
                    let v = Int32(arr[b]) | (Int32(arr[b+1]) << 8) | (Int32(Int8(bitPattern: arr[b+2])) << 16)
                    acc += Float(v) / 8388608.0
                }
                mono.append(acc / Float(ch))
                i += ch
            }
        case (3, 32):
            let n = bytes.count / 4
            mono.reserveCapacity(n / ch)
            bytes.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Float32.self)
                var i = 0
                while i + ch <= n {
                    var acc: Float = 0
                    for c in 0..<ch { acc += p[i + c] }
                    mono.append(acc / Float(ch))
                    i += ch
                }
            }
        default:
            throw WAVError.unsupportedFormat("format tag \(format), \(bits)-bit")
        }

        return Audio(samples: mono, sampleRate: Double(sampleRate))
    }

    /// Read any audio file AVFoundation understands and return 16 kHz mono float.
    /// Used for the m4a/mp3 fixtures and for "transcribe this file" from the UI.
    public static func readAnyAsMono16k(_ url: URL) throws -> Audio {
        if url.pathExtension.lowercased() == "wav" {
            let a = try read(url)
            if abs(a.sampleRate - 16_000) < 1 { return a }
            return Audio(samples: try resample(a.samples, from: a.sampleRate, to: 16_000), sampleRate: 16_000)
        }
        let file = try AVAudioFile(forReading: url)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
            throw WAVError.unsupportedFormat(url.pathExtension)
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        var out: [Float] = []
        let inCapacity: AVAudioFrameCount = 16_384
        var reachedEnd = false

        while !reachedEnd {
            let ratio = target.sampleRate / file.processingFormat.sampleRate
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: target,
                                                frameCapacity: AVAudioFrameCount(Double(inCapacity) * ratio) + 1024) else { break }
            var error: NSError?
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: inCapacity) else {
                    outStatus.pointee = .endOfStream; return nil
                }
                do { try file.read(into: inBuf, frameCount: inCapacity) } catch {
                    outStatus.pointee = .endOfStream; return nil
                }
                if inBuf.frameLength == 0 { outStatus.pointee = .endOfStream; return nil }
                outStatus.pointee = .haveData
                return inBuf
            }
            if status == .error { throw error ?? WAVError.truncated }
            if outBuf.frameLength > 0, let p = outBuf.floatChannelData?[0] {
                out.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(outBuf.frameLength)))
            }
            if status == .endOfStream || status == .inputRanDry && outBuf.frameLength == 0 { reachedEnd = true }
            if status == .endOfStream { reachedEnd = true }
        }
        return Audio(samples: out, sampleRate: 16_000)
    }

    /// Linear-interpolation resampler. Only used for offline fixture handling where
    /// AVAudioConverter would be overkill; the live path uses AVAudioConverter.
    public static func resample(_ samples: [Float], from: Double, to: Double) throws -> [Float] {
        guard from > 0, to > 0 else { return samples }
        if abs(from - to) < 0.5 { return samples }
        let ratio = to / from
        let outCount = Int((Double(samples.count) * ratio).rounded(.down))
        guard outCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let pos = Double(i) / ratio
            let i0 = Int(pos)
            let i1 = min(i0 + 1, samples.count - 1)
            let frac = Float(pos - Double(i0))
            out[i] = samples[i0] * (1 - frac) + samples[i1] * frac
        }
        return out
    }
}
