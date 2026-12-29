/// Time-domain speed change via linear-interpolation resampling.
/// Same approach (and same pitch-shift trade-off at extreme values) as the
/// upstream Python and Swift Fish implementations.
public enum SpeedAdjust {
    /// The speeds a render may use — the Studio slider's range. A caller value
    /// outside it is clamped, not honoured: `speed` divides the output length,
    /// so `1e-30` trapped on the `Int` conversion and `1e-4` asked for
    /// `count × 10⁴` floats (tens of GB) before this.
    public static let range: ClosedRange<Float> = 0.5...2.0

    /// A positive `speed` clamped into ``range``. Zero, negative and NaN are
    /// returned unchanged so `RequestPlanner` still rejects them as
    /// `EngineError.invalidSpeed` (a 400 at the API) rather than silently
    /// rendering at some other speed.
    public static func clamp(_ speed: Float) -> Float {
        guard speed > 0 else { return speed }
        return min(max(speed, range.lowerBound), range.upperBound)
    }

    static func apply(_ samples: [Float], speed rawSpeed: Float) -> [Float] {
        let speed = clamp(rawSpeed)
        // A non-positive/NaN speed never reaches here through the planner;
        // return the take unchanged rather than trap if one ever does.
        guard speed > 0, abs(speed - 1.0) > 1e-6, !samples.isEmpty else { return samples }
        let newCount = max(1, Int(Float(samples.count) / speed))
        var out = [Float](repeating: 0, count: newCount)
        let step = Float(samples.count) / Float(newCount)
        for i in 0..<newCount {
            let pos = Float(i) * step
            let idx = Int(pos)
            let frac = pos - Float(idx)
            let next = min(idx + 1, samples.count - 1)
            out[i] = samples[idx] * (1 - frac) + samples[next] * frac
        }
        return out
    }
}
