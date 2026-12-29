import Foundation

enum NewsAudioAssembler {
    static func resample(_ samples: [Float], from sourceRate: Int, to sampleRate: Int) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, sampleRate > 0 else { return [] }
        guard sourceRate != sampleRate else { return samples }
        let ratio = Double(sourceRate) / Double(sampleRate)
        let frameCount = max(1, Int((Double(samples.count) / ratio).rounded()))
        return (0..<frameCount).map { frame in
            let input = Double(frame) * ratio
            let left = min(samples.count - 1, Int(input))
            let right = min(samples.count - 1, left + 1)
            let fraction = Float(input - Double(left))
            return samples[left] + (samples[right] - samples[left]) * fraction
        }
    }

    static func silence(seconds: TimeInterval, sampleRate: Int) -> [Float] {
        guard seconds.isFinite, seconds > 0, sampleRate > 0 else { return [] }
        return Array(repeating: 0, count: Int((seconds * Double(sampleRate)).rounded()))
    }

    static func chime(sampleRate: Int) -> [Float] {
        guard sampleRate > 0 else { return [] }
        let frameCount = Int((Double(sampleRate) * 0.3).rounded())
        let fadeFrames = max(1, Int((Double(sampleRate) * 0.01).rounded()))
        return [880.0, 1320.0].flatMap { frequency in
            (0..<frameCount).map { frame in
                let envelope = min(1, Double(min(frame, frameCount - 1 - frame)) / Double(fadeFrames))
                let phase = 2 * Double.pi * frequency * Double(frame) / Double(sampleRate)
                return Float(0.1 * envelope * sin(phase))
            }
        }
    }
}
