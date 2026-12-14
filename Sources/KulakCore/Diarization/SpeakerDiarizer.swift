import Foundation
import Accelerate

/// Splits the far-end audio into distinct speakers.
///
/// Scope note, because this is the weakest link in the pipeline and should be read
/// that way: the microphone stream is already known to be the user, so this only ever
/// runs on the remote stream. It takes the utterance boundaries Whisper already found,
/// fingerprints each one with pooled MFCC statistics, and clusters those fingerprints.
/// It does not re-segment audio, so a single Whisper segment containing two people
/// talking over each other is attributed to one of them.
///
/// Expect it to be reliable at telling two clearly different voices apart and
/// unreliable with five similar ones on a noisy line. Speaker labels in the export
/// are a convenience, not evidence.
public enum SpeakerDiarizer {

    public struct Options: Sendable {
        /// Never propose more than this many distinct voices.
        public var maxSpeakers: Int
        /// Cosine distance above which two utterances are treated as different people.
        /// Tuned on the multilingual fixture; higher merges more.
        public var mergeThreshold: Float
        /// Utterances shorter than this carry too little signal to fingerprint and
        /// inherit the previous speaker instead.
        public var minSecondsForEmbedding: Double

        public init(maxSpeakers: Int = 6,
                    mergeThreshold: Float = 0.045,
                    minSecondsForEmbedding: Double = 1.0) {
            self.maxSpeakers = maxSpeakers
            self.mergeThreshold = mergeThreshold
            self.minSecondsForEmbedding = minSecondsForEmbedding
        }
    }

    /// Attach speaker labels to segments taken from a single audio stream.
    public static func assignSpeakers(to segments: [TranscriptSegment],
                                      audio: [Float],
                                      sampleRate: Double,
                                      options: Options = Options(),
                                      labelPrefix: String = "Speaker") -> [TranscriptSegment] {
        guard segments.count > 1 else {
            return segments.map { var s = $0; s.speaker = "\(labelPrefix) 1"; s.speakerCluster = 0; return s }
        }

        let extractor = MFCCExtractor(sampleRate: sampleRate)
        var embeddings: [Int: [Float]] = [:]

        for (i, seg) in segments.enumerated() {
            guard seg.duration >= options.minSecondsForEmbedding else { continue }
            let from = Int(seg.start * sampleRate)
            let to = Int(seg.end * sampleRate)
            guard from >= 0, to <= audio.count, to > from else { continue }
            if let e = extractor.embedding(for: Array(audio[from..<to])) {
                embeddings[i] = e
            }
        }

        guard embeddings.count > 1 else {
            return segments.map { var s = $0; s.speaker = "\(labelPrefix) 1"; s.speakerCluster = 0; return s }
        }

        let indices = embeddings.keys.sorted()
        let matrix = indices.map { embeddings[$0]! }
        let clusters = agglomerativeCluster(matrix,
                                            threshold: options.mergeThreshold,
                                            maxClusters: options.maxSpeakers)

        // Number speakers by first appearance so "Speaker 1" is whoever talks first.
        var clusterToLabel: [Int: Int] = [:]
        var next = 1
        var assignment: [Int: Int] = [:]
        for (slot, segIndex) in indices.enumerated() {
            let c = clusters[slot]
            if clusterToLabel[c] == nil { clusterToLabel[c] = next; next += 1 }
            assignment[segIndex] = clusterToLabel[c]!
        }

        // Short segments with no fingerprint inherit the nearest labelled neighbour.
        var out = segments
        var lastLabel = 1
        for i in 0..<out.count {
            if let label = assignment[i] {
                lastLabel = label
            } else if let nextLabel = (i..<out.count).compactMap({ assignment[$0] }).first {
                lastLabel = nextLabel
            }
            out[i].speaker = "\(labelPrefix) \(lastLabel)"
            out[i].speakerCluster = lastLabel - 1
        }
        return out
    }

    // MARK: - Clustering

    public static func cosineDistance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 2 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        // Inputs are unit-normalised, so the dot product is already the cosine.
        return 1 - max(-1, min(1, dot))
    }

    /// Average-linkage agglomerative clustering with an elbow cut.
    ///
    /// A fixed distance threshold does not survive contact with real audio. Measured on
    /// the fixtures, two halves of one speaker sit 0.007 to 0.036 apart while two
    /// different speakers sit 0.040 to 0.097 apart: the separation is real but the
    /// absolute numbers are small and they move with the recording, so any constant is
    /// either too eager or too shy on the next call.
    ///
    /// Instead the full merge sequence is run and the distance at each step recorded.
    /// The cut goes where merging suddenly becomes much more expensive, which is the
    /// point where the algorithm started joining people rather than joining one
    /// person's utterances. If no step stands out, the answer is one speaker: inventing
    /// a second speaker from noise is worse than under-reporting.
    public static func agglomerativeCluster(_ points: [[Float]],
                                            threshold: Float,
                                            maxClusters: Int,
                                            minJumpRatio: Float = 1.6,
                                            minAbsoluteSeparation: Float = 0.02) -> [Int] {
        let n = points.count
        guard n > 0 else { return [] }
        guard n > 1 else { return [0] }

        var distance = [[Float]](repeating: [Float](repeating: 0, count: n), count: n)
        for i in 0..<n {
            for j in (i + 1)..<n {
                let d = cosineDistance(points[i], points[j])
                distance[i][j] = d
                distance[j][i] = d
            }
        }

        func averageLinkage(_ a: [Int], _ b: [Int]) -> Float {
            var total: Float = 0
            for i in a { for j in b { total += distance[i][j] } }
            return total / Float(a.count * b.count)
        }

        // Record the whole merge sequence: which pair, at what distance.
        var members: [[Int]] = (0..<n).map { [$0] }
        var alive = [Bool](repeating: true, count: n)
        var history: [(distance: Float, a: Int, b: Int)] = []

        var clusterCount = n
        while clusterCount > 1 {
            var best: (Float, Int, Int) = (.greatestFiniteMagnitude, -1, -1)
            for i in 0..<n where alive[i] {
                for j in (i + 1)..<n where alive[j] {
                    let d = averageLinkage(members[i], members[j])
                    if d < best.0 { best = (d, i, j) }
                }
            }
            guard best.1 >= 0 else { break }
            history.append((best.0, best.1, best.2))
            members[best.1] += members[best.2]
            members[best.2] = []
            alive[best.2] = false
            clusterCount -= 1
        }

        // Walk the merges and find the biggest jump in cost. `history[i]` leaves
        // n - i - 1 clusters behind it.
        var chosenClusterCount = 1
        var bestRatio: Float = 0
        for i in 1..<max(1, history.count) {
            let previous = max(history[i - 1].distance, 1e-6)
            let current = history[i].distance
            let clustersIfCutHere = n - i          // cut before applying history[i]
            guard clustersIfCutHere <= maxClusters, clustersIfCutHere > 1 else { continue }
            let ratio = current / previous
            if ratio > bestRatio && ratio >= minJumpRatio && current >= minAbsoluteSeparation {
                bestRatio = ratio
                chosenClusterCount = clustersIfCutHere
            }
        }

        // A two-point set has no jump to measure, so fall back to the plain threshold.
        if history.count == 1 {
            chosenClusterCount = (history[0].distance > threshold && maxClusters >= 2) ? 2 : 1
        }

        // Replay the merges, stopping once the chosen number of clusters is reached.
        members = (0..<n).map { [$0] }
        alive = [Bool](repeating: true, count: n)
        var remaining = n
        for step in history {
            if remaining <= chosenClusterCount { break }
            members[step.a] += members[step.b]
            members[step.b] = []
            alive[step.b] = false
            remaining -= 1
        }

        var labels = [Int](repeating: 0, count: n)
        var id = 0
        for i in 0..<n where alive[i] {
            for m in members[i] { labels[m] = id }
            id += 1
        }
        return labels
    }
}
