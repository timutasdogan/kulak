import Foundation
import CoreAudio
import AudioToolbox

/// Errors thrown by the Core Audio layer. Every case carries enough context to
/// put a useful sentence in front of the user instead of a bare OSStatus.
public enum AudioError: LocalizedError {
    case osStatus(String, OSStatus)
    case noOutputDevice
    case noMatchingProcess(String)
    case tapFormatUnavailable
    case permissionDenied(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .osStatus(let what, let status):
            return "\(what) failed: \(Self.describe(status))"
        case .noOutputDevice:
            return "No default audio output device is available."
        case .noMatchingProcess(let hint):
            return "No running audio process matched \(hint). Is the meeting actually playing audio?"
        case .tapFormatUnavailable:
            return "The audio tap did not report a usable stream format."
        case .permissionDenied(let what):
            return "Permission denied for \(what). Grant it in System Settings, then restart Kulak."
        case .unsupported(let what):
            return "Unsupported: \(what)"
        }
    }

    /// Turn an OSStatus into something readable. Core Audio codes are usually
    /// four-char codes, so print both the number and the ASCII form.
    static func describe(_ status: OSStatus) -> String {
        let n = UInt32(bitPattern: status)
        let chars = [
            UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF),
            UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF),
        ]
        let printable = chars.allSatisfy { $0 >= 32 && $0 < 127 }
        let fourCC = printable ? String(decoding: chars, as: UTF8.self) : "----"
        let known: [OSStatus: String] = [
            kAudioHardwareNotRunningError: "hardware not running",
            kAudioHardwareUnspecifiedError: "unspecified error",
            kAudioHardwareUnknownPropertyError: "unknown property",
            kAudioHardwareBadPropertySizeError: "bad property size",
            kAudioHardwareIllegalOperationError: "illegal operation (often: missing permission)",
            kAudioHardwareBadObjectError: "bad object id",
            kAudioHardwareBadDeviceError: "bad device id",
            kAudioHardwareBadStreamError: "bad stream id",
            kAudioHardwareUnsupportedOperationError: "unsupported operation",
            kAudioHardwareNotReadyError: "not ready",
        ]
        if let k = known[status] { return "\(status) '\(fourCC)' (\(k))" }
        return "\(status) '\(fourCC)'"
    }
}

@inline(__always)
func checkErr(_ what: String, _ body: @autoclosure () -> OSStatus) throws {
    let status = body()
    guard status == noErr else { throw AudioError.osStatus(what, status) }
}

/// Thin typed wrapper over AudioObjectGetPropertyData so call sites stay readable.
public enum AudioObject {

    public static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func has(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        return AudioObjectHasProperty(id, &a)
    }

    public static func dataSize(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> UInt32 {
        var a = address
        var size: UInt32 = 0
        try checkErr("AudioObjectGetPropertyDataSize(\(fourCC(address.mSelector)))",
                     AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size))
        return size
    }

    /// Read a fixed-size value (Int, struct, AudioObjectID, ...).
    public static func value<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, as type: T.Type = T.self) throws -> T {
        var a = address
        var size = UInt32(MemoryLayout<T>.size)
        let ptr = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { ptr.deallocate() }
        try checkErr("AudioObjectGetPropertyData(\(fourCC(address.mSelector)))",
                     AudioObjectGetPropertyData(id, &a, 0, nil, &size, ptr))
        return ptr.pointee
    }

    /// Read a variable-length array property (device lists, process lists, stream lists).
    public static func array<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, of type: T.Type = T.self) throws -> [T] {
        var a = address
        var size: UInt32 = 0
        try checkErr("AudioObjectGetPropertyDataSize(\(fourCC(address.mSelector)))",
                     AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size))
        let count = Int(size) / MemoryLayout<T>.size
        guard count > 0 else { return [] }
        var out = [T](unsafeUninitializedCapacity: count) { buf, initialised in
            initialised = count
            _ = buf
        }
        try out.withUnsafeMutableBufferPointer { buf in
            try checkErr("AudioObjectGetPropertyData(\(fourCC(address.mSelector)))",
                         AudioObjectGetPropertyData(id, &a, 0, nil, &size, buf.baseAddress!))
        }
        return out
    }

    /// Read a CFString property. Core Audio hands back a +1 reference.
    public static func string(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> String {
        var a = address
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: CFString? = nil
        try withUnsafeMutablePointer(to: &value) { ptr in
            try checkErr("AudioObjectGetPropertyData(\(fourCC(address.mSelector)))",
                         AudioObjectGetPropertyData(id, &a, 0, nil, &size, ptr))
        }
        guard let value else { throw AudioError.osStatus("read string \(fourCC(address.mSelector))", kAudioHardwareUnknownPropertyError) }
        return value as String
    }

    public static func fourCC(_ selector: AudioObjectPropertySelector) -> String {
        let n = UInt32(selector)
        let chars = [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
        guard chars.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return "\(selector)" }
        return String(decoding: chars, as: UTF8.self)
    }
}

// MARK: - System devices

public enum AudioDevices {

    public static func defaultOutputDeviceID() throws -> AudioObjectID {
        let addr = AudioObject.address(kAudioHardwarePropertyDefaultOutputDevice)
        let id: AudioObjectID = try AudioObject.value(AudioObjectID(kAudioObjectSystemObject), addr)
        guard id != kAudioObjectUnknown else { throw AudioError.noOutputDevice }
        return id
    }

    public static func defaultInputDeviceID() throws -> AudioObjectID {
        let addr = AudioObject.address(kAudioHardwarePropertyDefaultInputDevice)
        return try AudioObject.value(AudioObjectID(kAudioObjectSystemObject), addr)
    }

    public static func uid(of deviceID: AudioObjectID) throws -> String {
        try AudioObject.string(deviceID, AudioObject.address(kAudioDevicePropertyDeviceUID))
    }

    public static func name(of deviceID: AudioObjectID) throws -> String {
        try AudioObject.string(deviceID, AudioObject.address(kAudioObjectPropertyName))
    }

    public static func nominalSampleRate(of deviceID: AudioObjectID) throws -> Double {
        try AudioObject.value(deviceID, AudioObject.address(kAudioDevicePropertyNominalSampleRate))
    }
}

// MARK: - Audio process objects

/// One process that Core Audio knows about, i.e. something that can make sound.
public struct AudioProcessInfo: Sendable, Equatable, Hashable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    public let isRunningOutput: Bool

    /// Best-effort human name, resolved from the running application list.
    public var displayName: String {
        if let bundleID, let last = bundleID.split(separator: ".").last { return String(last) }
        return "pid \(pid)"
    }
}

public enum AudioProcesses {

    /// Every process object currently registered with the HAL.
    public static func all() throws -> [AudioProcessInfo] {
        let addr = AudioObject.address(kAudioHardwarePropertyProcessObjectList)
        let ids: [AudioObjectID] = try AudioObject.array(AudioObjectID(kAudioObjectSystemObject), addr)
        return ids.compactMap { id in
            let pid: pid_t = (try? AudioObject.value(id, AudioObject.address(kAudioProcessPropertyPID))) ?? -1
            let bundle = try? AudioObject.string(id, AudioObject.address(kAudioProcessPropertyBundleID))
            let runningOut: UInt32 = (try? AudioObject.value(id, AudioObject.address(kAudioProcessPropertyIsRunningOutput))) ?? 0
            guard pid > 0 else { return nil }
            return AudioProcessInfo(objectID: id, pid: pid, bundleID: bundle, isRunningOutput: runningOut != 0)
        }
    }

    /// Processes whose bundle ID contains any of the given fragments (case-insensitive).
    /// Browsers spawn helper processes, so several object IDs can match one app.
    public static func matching(bundleFragments: [String]) throws -> [AudioProcessInfo] {
        let needles = bundleFragments.map { $0.lowercased() }
        return try all().filter { proc in
            guard let b = proc.bundleID?.lowercased() else { return false }
            return needles.contains { b.contains($0) }
        }
    }

    /// Everything currently pushing audio out, regardless of who it belongs to.
    public static func currentlyPlaying() throws -> [AudioProcessInfo] {
        try all().filter(\.isRunningOutput)
    }
}
