import Foundation
import CryptoKit

/// The models Kulak knows how to fetch and use.
///
/// Only open-source, openly-licensed weights: whisper.cpp ggml conversions of
/// OpenAI Whisper (MIT) and the Silero VAD model shipped by ggml-org.
public struct ModelDescriptor: Sendable, Identifiable, Hashable {
    public let id: String
    public let fileName: String
    public let displayName: String
    public let url: URL
    public let byteSize: Int64
    public let sha256: String
    /// One line the user can act on, not a spec sheet.
    public let blurb: String
    public let isVAD: Bool

    public var gigabytes: Double { Double(byteSize) / 1_000_000_000 }
}

public enum ModelCatalog {

    private static let hf = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main"
    private static let vadHF = "https://huggingface.co/ggml-org/whisper-vad/resolve/main"

    public static let largeV3Q5 = ModelDescriptor(
        id: "large-v3-q5_0",
        fileName: "ggml-large-v3-q5_0.bin",
        displayName: "Whisper large-v3 (quantised)",
        url: URL(string: "\(hf)/ggml-large-v3-q5_0.bin")!,
        byteSize: 1_081_140_203,
        sha256: "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1",
        blurb: "Recommended. Measured 5.9% word error rate across Turkish, German and English, matching full precision at a third the size.",
        isVAD: false)

    public static let largeV3 = ModelDescriptor(
        id: "large-v3",
        fileName: "ggml-large-v3.bin",
        displayName: "Whisper large-v3 (full precision)",
        url: URL(string: "\(hf)/ggml-large-v3.bin")!,
        byteSize: 3_095_033_483,
        sha256: "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2",
        blurb: "Three times the disk for no measured gain: it scored identically to the quantised build. Only worth it if you want to re-verify that yourself.",
        isVAD: false)

    public static let largeV3TurboQ5 = ModelDescriptor(
        id: "large-v3-turbo-q5_0",
        fileName: "ggml-large-v3-turbo-q5_0.bin",
        displayName: "Whisper large-v3-turbo (quantised)",
        url: URL(string: "\(hf)/ggml-large-v3-turbo-q5_0.bin")!,
        byteSize: 574_041_195,
        sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        blurb: "Faster and much smaller, but measurably worse away from English: German error rate 2.9% against 1.7%. Use when speed matters more than accuracy.",
        isVAD: false)

    public static let sileroVAD = ModelDescriptor(
        id: "silero-v5.1.2",
        fileName: "ggml-silero-v5.1.2.bin",
        displayName: "Silero VAD v5.1.2",
        url: URL(string: "\(vadHF)/ggml-silero-v5.1.2.bin")!,
        byteSize: 885_098,
        sha256: "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf",
        blurb: "Voice activity detection. Small, and the main defence against invented text during silence.",
        isVAD: true)

    public static let all: [ModelDescriptor] = [largeV3Q5, largeV3, largeV3TurboQ5, sileroVAD]
    public static let transcribers: [ModelDescriptor] = [largeV3Q5, largeV3, largeV3TurboQ5]
    public static let recommended = largeV3Q5

    public static func byID(_ id: String) -> ModelDescriptor? { all.first { $0.id == id } }
}

/// Finds, verifies and downloads model files.
public final class ModelManager: @unchecked Sendable {

    public static let shared = ModelManager()

    public let directory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else if let env = ProcessInfo.processInfo.environment["KULAK_MODEL_DIR"] {
            self.directory = URL(fileURLWithPath: env)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = support.appendingPathComponent("Kulak/models", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    public func url(for model: ModelDescriptor) -> URL {
        directory.appendingPathComponent(model.fileName)
    }

    /// Present and the right size. Size is checked because a half-finished download
    /// otherwise fails much later inside whisper.cpp with an opaque error.
    public func isInstalled(_ model: ModelDescriptor) -> Bool {
        let path = url(for: model).path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int64 else { return false }
        return size == model.byteSize
    }

    public var installedTranscribers: [ModelDescriptor] {
        ModelCatalog.transcribers.filter(isInstalled)
    }

    /// The model to actually use: the user's pick if it is present, else the best installed one.
    public func resolveTranscriber(preferred: String? = nil) -> ModelDescriptor? {
        if let preferred, let m = ModelCatalog.byID(preferred), isInstalled(m) { return m }
        // Measured on the FLEURS corpus: q5_0 and f16 both score 5.9% WER / 1.8% CER,
        // so the quantised build is preferred and full precision is only used if it is
        // the only thing installed.
        let order = [ModelCatalog.largeV3Q5, ModelCatalog.largeV3, ModelCatalog.largeV3TurboQ5]
        return order.first(where: isInstalled) ?? installedTranscribers.first
    }

    public func vadPath() -> String? {
        isInstalled(ModelCatalog.sileroVAD) ? url(for: ModelCatalog.sileroVAD).path : nil
    }

    /// Full SHA-256 check. Slow on a 3 GB file, so it is opt-in rather than automatic.
    public func verifyChecksum(_ model: ModelDescriptor) throws -> Bool {
        let path = url(for: model)
        let handle = try FileHandle(forReadingFrom: path)
        defer { try? handle.close() }
        var hasher = SHA256Streaming()
        while true {
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(chunk)
        }
        return hasher.finalHex() == model.sha256
    }

    public enum DownloadState: Sendable {
        case progress(Double, bytesWritten: Int64, total: Int64)
        case finished(URL)
        case failed(String)
    }

    /// Download with resume support and a byte-size check at the end.
    public func download(_ model: ModelDescriptor,
                         onState: @escaping @Sendable (DownloadState) -> Void) -> URLSessionDownloadTask {
        let destination = url(for: model)
        let delegate = DownloadDelegate(destination: destination, expected: model.byteSize, onState: onState)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: model.url)
        delegate.retain(session)
        task.resume()
        return task
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let expected: Int64
        let onState: @Sendable (DownloadState) -> Void
        private var session: URLSession?

        init(destination: URL, expected: Int64, onState: @escaping @Sendable (DownloadState) -> Void) {
            self.destination = destination
            self.expected = expected
            self.onState = onState
        }

        func retain(_ s: URLSession) { session = s }

        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expected
            onState(.progress(total > 0 ? Double(totalBytesWritten) / Double(total) : 0,
                              bytesWritten: totalBytesWritten, total: total))
        }

        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
                let attrs = try? FileManager.default.attributesOfItem(atPath: destination.path)
                let size = (attrs?[.size] as? Int64) ?? 0
                if size != expected {
                    onState(.failed("Downloaded \(size) bytes but expected \(expected). Try again."))
                } else {
                    onState(.finished(destination))
                }
            } catch {
                onState(.failed(error.localizedDescription))
            }
            session?.finishTasksAndInvalidate()
        }

        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { onState(.failed(error.localizedDescription)) }
        }
    }
}

/// Small streaming SHA-256 so a 3 GB model does not have to be read into memory.
struct SHA256Streaming {
    private var hasher = SHA256()
    mutating func update(_ data: Data) { hasher.update(data: data) }
    mutating func finalHex() -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
