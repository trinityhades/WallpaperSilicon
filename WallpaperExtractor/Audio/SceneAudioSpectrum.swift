import Accelerate
import Foundation

/// The sound spectrum a scene sees during one frame. Values are 0 in silence
/// and usually peak near 1; band 0 is the lowest frequency.
nonisolated struct SceneAudioSpectrum: Equatable, Sendable {
    static let bandCount = 64
    static let silent = SceneAudioSpectrum(left: [], right: [])

    enum Channel: Sendable { case left, right, average }

    private struct Resolutions: Equatable, Sendable {
        let bands64: [Double]
        let bands32: [Double]
        let bands16: [Double]

        init(_ bands: [Double]) {
            // Coarser spectra keep the louder of two neighbours.
            func halved(_ values: [Double]) -> [Double] {
                stride(from: 0, to: values.count, by: 2).map { max(values[$0], values[$0 + 1]) }
            }
            bands64 = bands
            bands32 = halved(bands)
            bands16 = halved(bands32)
        }
    }

    private let left: Resolutions
    private let right: Resolutions
    private let average: Resolutions

    /// Takes 64 bands per channel; missing or invalid bands are silent.
    init(left: [Double], right: [Double]) {
        func sanitized(_ bands: [Double]) -> [Double] {
            (0..<Self.bandCount).map { index in
                guard index < bands.count, bands[index].isFinite else { return 0 }
                return max(0, bands[index])
            }
        }
        let l = sanitized(left), r = sanitized(right)
        self.left = Resolutions(l)
        self.right = Resolutions(r)
        average = Resolutions(zip(l, r).map { ($0 + $1) / 2 })
    }

    /// `resolution` is 16, 32 or 64.
    func bands(_ resolution: Int, _ channel: Channel) -> [Double] {
        let source: Resolutions
        switch channel {
        case .left: source = left
        case .right: source = right
        case .average: source = average
        }
        switch resolution {
        case 64: return source.bands64
        case 32: return source.bands32
        default: return source.bands16
        }
    }

    /// Bands for a `g_AudioSpectrum<16|32|64><Left|Right>` shader input.
    func bands(forUniform name: String) -> [Double]? {
        guard let (resolution, channel) = Self.uniform(named: name) else { return nil }
        return bands(resolution, channel)
    }

    static func uniform(named name: String) -> (resolution: Int, channel: Channel)? {
        let key = name.lowercased().replacingOccurrences(of: "_", with: "")
        let prefix = "gaudiospectrum"
        guard key.hasPrefix(prefix) else { return nil }
        switch key.dropFirst(prefix.count) {
        case "16left": return (16, .left)
        case "16right": return (16, .right)
        case "32left": return (32, .left)
        case "32right": return (32, .right)
        case "64left": return (64, .left)
        case "64right": return (64, .right)
        default: return nil
        }
    }
}

/// The `audioprocessing*` fields of a particle component: how loud a range of
/// the 16-band spectrum has to be for the component to act.
nonisolated struct SceneAudioResponse: Equatable, Sendable {
    /// 1 follows the left channel, 2 the right and 3 their average.
    let mode: Int
    let lowerBound: Double
    let upperBound: Double
    let exponent: Double
    let bands: ClosedRange<Int>

    init(mode: Int, bounds: [Double] = [0.8, 1], exponent: Double = 2,
        firstBand: Int = 0, lastBand: Int = 1) {
        self.mode = mode
        lowerBound = bounds.first ?? 0.8
        upperBound = bounds.count > 1 ? bounds[1] : 1
        self.exponent = exponent
        let first = min(15, max(0, firstBand)), last = min(15, max(0, lastBand))
        bands = min(first, last)...max(first, last)
    }

    /// 0 when the range is quieter than the lower bound, 1 at the upper bound.
    /// Without a spectrum there is nothing to follow, so the answer is 0.
    func level(in spectrum: SceneAudioSpectrum?) -> Double {
        guard let spectrum else { return 0 }
        let values: [Double]
        switch mode {
        case 1: values = spectrum.bands(16, .left)
        case 2: values = spectrum.bands(16, .right)
        case 3: values = zip(spectrum.bands(16, .left), spectrum.bands(16, .right)).map { ($0 + $1) / 2 }
        default: return 0
        }
        let peak = values[bands].max() ?? 0
        let amount: Double
        if upperBound == lowerBound {
            amount = peak >= lowerBound ? 1 : 0
        } else {
            amount = min(1, max(0, (peak - lowerBound) / (upperBound - lowerBound)))
        }
        let level = pow(amount * amount * (3 - 2 * amount), exponent)
        return level.isNaN ? 1 : min(1, max(0, level))
    }
}

/// Turns raw band magnitudes into the values scenes are authored against.
///
/// Each group of eight bands is scaled by its own slowly moving peak, so quiet
/// music still reaches the bounds authors chose, then smoothed over time.
nonisolated struct SceneAudioNormalizer {
    private static let silence = 0.0001
    private var peaks = [Double](repeating: 0, count: 16)
    private var filtered = [Double](repeating: 0, count: 128)
    private var shown = [Double](repeating: 0, count: 128)

    mutating func next(left: [Double], right: [Double], interval: Double) -> SceneAudioSpectrum {
        let raw = left + right
        guard raw.count == shown.count else { return .silent }
        let step = min(1, max(0, interval))
        let groups = (0..<16).map { raw[($0 * 8)..<($0 * 8 + 8)].max() ?? 0 }
        let loudest = groups.max() ?? 0
        if peaks[0] <= Self.silence, loudest >= Self.silence {
            peaks = [Double](repeating: 1, count: 16)
        }
        for index in peaks.indices {
            let difference = max(loudest * 0.333, groups[index]) - peaks[index]
            peaks[index] += difference > 0 ? min(step, difference) : max(-step * 0.5, difference)
        }
        guard loudest >= Self.silence else { return .silent }
        let response = min(1, step * 20), limit = min(1, step * 40)
        for index in raw.indices {
            filtered[index] += (raw[index] / max(0.001, peaks[index / 8]) - filtered[index]) * response
            shown[index] += min(limit, max(-limit, filtered[index] - shown[index]))
        }
        return SceneAudioSpectrum(left: Array(shown[..<64]), right: Array(shown[64...]))
    }
}

/// Measures 64 bands between roughly 23 Hz and 15 kHz.
nonisolated final class SceneAudioAnalyzer {
    private static let usedBins = 640
    /// Seconds of sound behind each spectrum.
    static let window = 0.029
    /// Magnitude of a full-scale tone, which sets how fast the normalizer adapts.
    private static let fullScale = 54.2

    private var setup: FFTSetup?
    private var log2Size: vDSP_Length = 0

    deinit { if let setup { vDSP_destroy_fftsetup(setup) } }

    func bands(samples: [Float], sampleRate: Double) -> [Double] {
        let empty = [Double](repeating: 0, count: SceneAudioSpectrum.bandCount)
        guard samples.count >= 16, sampleRate > 0 else { return empty }
        // Keep bins close to 23 Hz wide at every sample rate.
        let exponent = max(8, min(15, (log2(sampleRate / 22.97)).rounded()))
        let size = 1 << Int(exponent), half = size / 2
        if log2Size != vDSP_Length(exponent) || setup == nil {
            if let setup { vDSP_destroy_fftsetup(setup) }
            log2Size = vDSP_Length(exponent)
            setup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2))
        }
        guard let setup else { return empty }

        let used = samples.suffix(size)
        let mean = vDSP.mean(used)
        var padded = [Float](repeating: 0, count: size)
        for (index, sample) in used.enumerated() { padded[index] = sample - mean }
        var real = [Float](repeating: 0, count: half), imaginary = real
        var power = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realPointer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                guard let realBase = realPointer.baseAddress,
                    let imaginaryBase = imaginaryPointer.baseAddress else { return }
                var split = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                padded.withUnsafeBytes { bytes in
                    guard let pairs = bytes.bindMemory(to: DSPComplex.self).baseAddress else { return }
                    vDSP_ctoz(pairs, 2, &split, 1, vDSP_Length(half))
                }
                vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
            }
        }

        // The packed real transform is twice as large as the plain one, so
        // dividing by the sample count gives the amplitude of a tone.
        let scale = Self.fullScale / Double(used.count)
        let last = Double(Self.usedBins - 1)
        var result = empty
        var band = 0
        for bin in 1..<min(Self.usedBins, half) {
            let position = Double(bin - 1) / last
            // Low bands get one bin each until the curve overtakes them.
            let target = min(63, Int(pow(position, 0.25) * 64))
            band = min(band + 1, target)
            // Music is loudest in the bass; this tilt evens the spectrum out.
            let weight = 0.501 - 0.499 * cos(.pi * position)
            let magnitude = sqrt(weight * Double(power[bin])) * scale
            if magnitude.isFinite { result[band] = max(result[band], magnitude) }
        }
        return result
    }
}
