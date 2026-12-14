import Foundation
import os.lock

/// Single-producer / single-consumer float ring buffer.
///
/// The producer is a Core Audio IO proc running on a realtime thread, so the
/// critical section is deliberately tiny: a memcpy and two index updates, no
/// allocation, no Swift runtime calls that could take a lock of their own.
/// Storage is allocated once up front and never grows.
public final class FloatRingBuffer: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var writeIndex = 0
    private var readIndex = 0
    private var lock = os_unfair_lock_s()

    /// Frames the producer had to throw away because the consumer fell behind.
    public private(set) var overflowCount: Int = 0

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        self.storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    public var count: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return availableUnlocked
    }

    private var availableUnlocked: Int {
        let diff = writeIndex - readIndex
        return diff >= 0 ? diff : diff + capacity * 2
    }

    /// Append frames. Called from the realtime thread.
    /// If the buffer is full the OLDEST audio is dropped, never the newest,
    /// because for live transcription a stale backlog is worth less than fresh speech.
    public func write(_ source: UnsafePointer<Float>, count n: Int) {
        guard n > 0 else { return }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if n > capacity {
            // Pathological single write: keep only the tail. Note the strict `>`:
            // a write of exactly `capacity` into an empty buffer is an ordinary full
            // write and must not come through here.
            let tail = source + (n - capacity)
            storage.update(from: tail, count: capacity)
            readIndex = 0
            writeIndex = capacity
            overflowCount += n - capacity
            return
        }

        let used = availableUnlocked
        let free = capacity - used
        if n > free {
            // Advance the read cursor past the frames we are about to clobber.
            let toDrop = n - free
            readIndex = (readIndex + toDrop) % (capacity * 2)
            overflowCount += toDrop
        }

        let start = writeIndex % capacity
        let firstChunk = min(n, capacity - start)
        (storage + start).update(from: source, count: firstChunk)
        if firstChunk < n {
            storage.update(from: source + firstChunk, count: n - firstChunk)
        }
        writeIndex = (writeIndex + n) % (capacity * 2)
    }

    /// Drain up to `max` frames. Called from a normal-priority consumer thread.
    public func read(max: Int) -> [Float] {
        os_unfair_lock_lock(&lock)
        let n = min(max, availableUnlocked)
        guard n > 0 else { os_unfair_lock_unlock(&lock); return [] }
        let start = readIndex % capacity
        var out = [Float](repeating: 0, count: n)
        out.withUnsafeMutableBufferPointer { dst in
            let firstChunk = min(n, capacity - start)
            dst.baseAddress!.update(from: storage + start, count: firstChunk)
            if firstChunk < n {
                (dst.baseAddress! + firstChunk).update(from: storage, count: n - firstChunk)
            }
        }
        readIndex = (readIndex + n) % (capacity * 2)
        os_unfair_lock_unlock(&lock)
        return out
    }

    public func drainAll() -> [Float] { read(max: capacity) }

    public func reset() {
        os_unfair_lock_lock(&lock)
        writeIndex = 0
        readIndex = 0
        overflowCount = 0
        os_unfair_lock_unlock(&lock)
    }
}
