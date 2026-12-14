import Foundation
import Accelerate

/// Mel-frequency cepstral coefficients, computed with Accelerate.
///
/// Used to build a cheap voice fingerprint per utterance so the far-end audio can be
/// split into distinct speakers without shipping a second neural model.
public struct MFCCExtractor {

    public let sampleRate: Double
    public let frameLength: Int      // samples per analysis frame
    public let hopLength: Int
    public let filterCount: Int      // mel filters
    public let coefficientCount: Int // cepstral coefficients kept

    private let fftSetup: vDSP.FFT<DSPSplitComplex>
    private let log2n: Int
    private let fftSize: Int
    private let window: [Float]
    private let melFilters: [[Float]]   // [filterCount][fftSize/2 + 1]
    private let dctMatrix: [[Float]]    // [coefficientCount][filterCount]

    public init(sampleRate: Double = 16_000,
                frameLength: Int = 400,      // 25 ms
                hopLength: Int = 160,        // 10 ms
                filterCount: Int = 26,
                coefficientCount: Int = 13) {
        self.sampleRate = sampleRate
        self.frameLength = frameLength
        self.hopLength = hopLength
        self.filterCount = filterCount
        self.coefficientCount = coefficientCount

        var n = 1
        var p = 0
        while n < frameLength { n <<= 1; p += 1 }
        self.fftSize = n
        self.log2n = p
        self.fftSetup = vDSP.FFT(log2n: vDSP_Length(p), radix: .radix2, ofType: DSPSplitComplex.self)!

        // Hamming window, the usual choice for speech.
        self.window = (0..<frameLength).map {
            0.54 - 0.46 * cos(2 * .pi * Float($0) / Float(frameLength - 1))
        }

        self.melFilters = Self.buildMelFilterbank(filterCount: filterCount,
                                                  fftSize: n,
                                                  sampleRate: sampleRate,
                                                  lowFreq: 80,
                                                  highFreq: min(7600, sampleRate / 2))
        self.dctMatrix = Self.buildDCT(coefficientCount: coefficientCount, filterCount: filterCount)
    }

    // MARK: - Filterbank

    static func hzToMel(_ hz: Double) -> Double { 2595 * log10(1 + hz / 700) }
    static func melToHz(_ mel: Double) -> Double { 700 * (pow(10, mel / 2595) - 1) }

    static func buildMelFilterbank(filterCount: Int, fftSize: Int, sampleRate: Double,
                                   lowFreq: Double, highFreq: Double) -> [[Float]] {
        let bins = fftSize / 2 + 1
        let lowMel = hzToMel(lowFreq), highMel = hzToMel(highFreq)
        let points = (0...(filterCount + 1)).map { i -> Double in
            melToHz(lowMel + (highMel - lowMel) * Double(i) / Double(filterCount + 1))
        }
        let binIndices = points.map { Int(floor(($0 / sampleRate) * Double(fftSize))) }

        var filters = [[Float]](repeating: [Float](repeating: 0, count: bins), count: filterCount)
        for m in 1...filterCount {
            let left = binIndices[m - 1], centre = binIndices[m], right = binIndices[m + 1]
            guard right > left else { continue }
            if centre > left {
                for k in left..<centre where k >= 0 && k < bins {
                    filters[m - 1][k] = Float(k - left) / Float(centre - left)
                }
            }
            if right > centre {
                for k in centre..<right where k >= 0 && k < bins {
                    filters[m - 1][k] = Float(right - k) / Float(right - centre)
                }
            }
        }
        return filters
    }

    static func buildDCT(coefficientCount: Int, filterCount: Int) -> [[Float]] {
        (0..<coefficientCount).map { i in
            (0..<filterCount).map { j in
                Float(cos(Double.pi * Double(i) * (Double(j) + 0.5) / Double(filterCount)))
            }
        }
    }

    // MARK: - Extraction

    /// One MFCC vector per frame.
    public func frames(from samples: [Float]) -> [[Float]] {
        guard samples.count >= frameLength else { return [] }
        var out: [[Float]] = []
        out.reserveCapacity((samples.count - frameLength) / hopLength + 1)

        var real = [Float](repeating: 0, count: fftSize / 2)
        var imag = [Float](repeating: 0, count: fftSize / 2)
        var padded = [Float](repeating: 0, count: fftSize)

        var start = 0
        while start + frameLength <= samples.count {
            // Pre-emphasis lifts the high frequencies where speaker identity lives.
            padded.withUnsafeMutableBufferPointer { p in
                p[0] = samples[start] * window[0]
                for i in 1..<frameLength {
                    p[i] = (samples[start + i] - 0.97 * samples[start + i - 1]) * window[i]
                }
                for i in frameLength..<fftSize { p[i] = 0 }
            }

            var magnitudes = [Float](repeating: 0, count: fftSize / 2 + 1)
            real.withUnsafeMutableBufferPointer { realPtr in
                imag.withUnsafeMutableBufferPointer { imagPtr in
                    var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                    padded.withUnsafeBufferPointer { p in
                        p.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { c in
                            vDSP_ctoz(c, 2, &split, 1, vDSP_Length(fftSize / 2))
                        }
                    }
                    fftSetup.forward(input: split, output: &split)
                    // vDSP packs Nyquist into imag[0]; unpack before taking magnitudes.
                    var nyquist = imagPtr[0]
                    imagPtr[0] = 0
                    var mags = [Float](repeating: 0, count: fftSize / 2)
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(fftSize / 2))
                    // vDSP's real FFT is scaled by 2; undo it so energies are comparable.
                    var scale: Float = 0.25
                    vDSP_vsmul(mags, 1, &scale, &mags, 1, vDSP_Length(fftSize / 2))
                    for i in 0..<(fftSize / 2) { magnitudes[i] = mags[i] }
                    magnitudes[fftSize / 2] = nyquist * nyquist * 0.25
                    nyquist = 0
                }
            }

            // Mel energies, then log, then DCT.
            var melEnergies = [Float](repeating: 0, count: filterCount)
            for m in 0..<filterCount {
                var acc: Float = 0
                vDSP_dotpr(melFilters[m], 1, magnitudes, 1, &acc, vDSP_Length(magnitudes.count))
                melEnergies[m] = log(max(acc, 1e-10))
            }

            var coeffs = [Float](repeating: 0, count: coefficientCount)
            for i in 0..<coefficientCount {
                var acc: Float = 0
                vDSP_dotpr(dctMatrix[i], 1, melEnergies, 1, &acc, vDSP_Length(filterCount))
                coeffs[i] = acc
            }
            out.append(coeffs)
            start += hopLength
        }
        return out
    }

    /// Pool frames into one fixed-length voice fingerprint: mean and standard
    /// deviation of the coefficients plus their first differences.
    /// Silent frames are dropped so a pause does not dilute the fingerprint.
    public func embedding(for samples: [Float]) -> [Float]? {
        let f = frames(from: samples)
        guard f.count >= 4 else { return nil }

        // Frame energy is coefficient 0; keep the louder half.
        let energies = f.map { $0[0] }
        let sorted = energies.sorted()
        let median = sorted[sorted.count / 2]
        var voiced = zip(f, energies).filter { $0.1 >= median - 1.0 }.map(\.0)
        if voiced.count < 4 { voiced = f }

        var deltas: [[Float]] = []
        for i in 1..<voiced.count {
            deltas.append(zip(voiced[i], voiced[i - 1]).map(-))
        }

        func meanStd(_ rows: [[Float]]) -> [Float] {
            guard let width = rows.first?.count, !rows.isEmpty else { return [] }
            var means = [Float](repeating: 0, count: width)
            var stds = [Float](repeating: 0, count: width)
            for c in 0..<width {
                let column = rows.map { $0[c] }
                var m: Float = 0, s: Float = 0
                vDSP_normalize(column, 1, nil, 1, &m, &s, vDSP_Length(column.count))
                means[c] = m
                stds[c] = s
            }
            return means + stds
        }

        // Coefficient 0 is loudness, not identity. Drop it from the mean so a
        // speaker who happens to be quieter is not treated as a different person.
        var emb = meanStd(voiced)
        if !emb.isEmpty { emb[0] = 0 }
        emb += meanStd(deltas)
        guard !emb.isEmpty else { return nil }

        // Unit-normalise so cosine distance is meaningful.
        var norm: Float = 0
        vDSP_svesq(emb, 1, &norm, vDSP_Length(emb.count))
        norm = sqrt(max(norm, 1e-9))
        return emb.map { $0 / norm }
    }
}
