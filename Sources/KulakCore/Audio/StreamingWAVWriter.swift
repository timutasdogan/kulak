import Foundation

/// Appends float samples to a 16-bit WAV file as they arrive.
///
/// Audio goes to disk during the call rather than being held in memory, so a crash
/// or a force-quit still leaves a recording that can be transcribed afterwards.
/// The RIFF sizes are patched on close, and also periodically, so a file recovered
/// from an interrupted session is still readable.
public final class StreamingWAVWriter: @unchecked Sendable {

    public let url: URL
    public let sampleRate: Double
    private var handle: FileHandle
    private var samplesWritten: Int = 0
    private let lock = NSLock()
    private var pendingSinceFlush = 0
    private var closed = false

    public var duration: TimeInterval { sampleRate > 0 ? Double(samplesWritten) / sampleRate : 0 }
    public var frameCount: Int { samplesWritten }

    public init(url: URL, sampleRate: Double = 16_000) throws {
        self.url = url
        self.sampleRate = sampleRate
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Self.header(sampleRate: sampleRate, dataBytes: 0))
        self.handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    deinit { try? close() }

    private static func header(sampleRate: Double, dataBytes: Int) -> Data {
        var out = Data(capacity: 44)
        func append<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func ascii(_ s: String) { out.append(contentsOf: Array(s.utf8)) }
        let channels: UInt16 = 1, bits: UInt16 = 16
        ascii("RIFF"); append(UInt32(36 + dataBytes)); ascii("WAVE")
        ascii("fmt "); append(UInt32(16)); append(UInt16(1)); append(channels)
        append(UInt32(sampleRate))
        append(UInt32(sampleRate) * UInt32(channels) * UInt32(bits / 8))
        append(channels * (bits / 8)); append(bits)
        ascii("data"); append(UInt32(dataBytes))
        return out
    }

    public func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }

        var bytes = Data(capacity: samples.count * 2)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            withUnsafeBytes(of: Int16(clamped * 32767.0).littleEndian) { bytes.append(contentsOf: $0) }
        }
        try handle.write(contentsOf: bytes)
        samplesWritten += samples.count
        pendingSinceFlush += samples.count

        // Patch the RIFF sizes every ~30 s so an interrupted file is still playable.
        if pendingSinceFlush >= Int(sampleRate * 30) {
            try patchSizes()
            pendingSinceFlush = 0
        }
    }

    private func patchSizes() throws {
        let dataBytes = samplesWritten * 2
        let offset = try handle.offset()
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: withUnsafeBytes(of: UInt32(36 + dataBytes).littleEndian) { Data($0) })
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: withUnsafeBytes(of: UInt32(dataBytes).littleEndian) { Data($0) })
        try handle.seek(toOffset: offset)
    }

    public func close() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        try patchSizes()
        try handle.close()
        closed = true
    }
}
