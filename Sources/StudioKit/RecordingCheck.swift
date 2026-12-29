import Accelerate
import Foundation

/// What about a recording will hurt a voice learned from it, checked before anyone waits for one.
///
/// The limits come from learning one clean voice again from damaged copies of its recording: without its
/// highs the likeness fell from 0.65 to 0.18, with noise to 0.39, with room echo to 0.48.
public struct RecordingCheck: Equatable, Sendable {
    public enum Problem: Equatable, Sendable { case muffled, noisy, short }

    /// Level of 4-7 kHz against 200-3000 Hz while someone is speaking, in dB. Clean speech: -10 to -37.
    public let highs: Double
    /// Speech against the quietest moments, in dB. Echo fills those too, so it reads as noise. Clean: over 30.
    public let clarity: Double
    public let seconds: Double

    public var problems: [Problem] {
        var out: [Problem] = []
        if highs < -42 { out.append(.muffled) }
        if clarity < 25 { out.append(.noisy) }
        if seconds < 15 { out.append(.short) }
        return out
    }

    /// nil when there's too little sound, or too low a sample rate, to judge.
    public init?(samples: [Float], sampleRate: Double) {
        let size = 2048, hop = 1024, half = size / 2
        guard sampleRate >= 15_000, samples.count > size * 8,
              let dft = vDSP.FFT(log2n: 11, radix: .radix2, ofType: DSPSplitComplex.self) else { return nil }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        var frames: [(power: [Float], energy: Float)] = []
        var re = [Float](repeating: 0, count: half), im = re
        let end = min(samples.count, Int(sampleRate * 90))
        for start in stride(from: 0, through: end - size, by: hop) {
            let frame = vDSP.multiply(samples[start ..< start + size], window)
            var power = [Float](repeating: 0, count: half)
            re.withUnsafeMutableBufferPointer { r in
                im.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    frame.withUnsafeBytes {
                        vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                    }
                    dft.forward(input: split, output: &split)
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
                }
            }
            let low = Int(100 / sampleRate * Double(size)) + 1
            frames.append((power, vDSP.sum(power[low...])))
        }
        frames.sort { $0.energy < $1.energy }
        let quiet = frames.prefix(max(1, frames.count * 8 / 100)), loud = frames.suffix(max(1, frames.count * 2 / 5))
        func band(_ from: Double, _ to: Double) -> Double {
            let bins = Int(from / sampleRate * Double(size)) ..< min(half, Int(to / sampleRate * Double(size)))
            return Double(loud.reduce(Float(0)) { $0 + vDSP.mean($1.power[bins]) }) / Double(loud.count)
        }
        func level(_ f: ArraySlice<(power: [Float], energy: Float)>) -> Double {
            Double(f.reduce(Float(0)) { $0 + $1.energy }) / Double(f.count)
        }
        let speech = band(200, 3000)
        guard speech > 0 else { return nil }
        highs = 10 * log10(max(band(4000, 7000), 1e-14) / speech)
        clarity = 10 * log10(level(loud) / max(level(quiet), 1e-14))
        seconds = Double(samples.count) / sampleRate
    }
}
