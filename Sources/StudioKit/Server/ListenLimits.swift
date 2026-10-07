import Foundation

/// Bounds on the `listen` tool's caller-supplied timings (HTTP `POST /listen`
/// and the MCP `listen` tool). They become `Duration.seconds(_:)`, which TRAPS
/// on overflow — `{"maxSeconds": 1e25}` killed the app/daemon — and a merely
/// huge value held the microphone and the shared request gate open forever.
/// Every value is clamped here, at the route, before it reaches the mic.
public enum ListenLimits {
    public static let defaultMaxSeconds: Double = 30
    public static let defaultSilenceSeconds: Double = 1.2
    /// Hard cap on one capture.
    public static let maxSecondsRange: ClosedRange<Double> = 1...120
    /// Trailing pause after speech that ends the turn.
    public static let silenceSecondsRange: ClosedRange<Double> = 0.2...10

    /// nil or NaN -> the default; anything else (±infinity, negatives, huge) is
    /// clamped into the range.
    public static func clamp(maxSeconds: Double?, silenceSeconds: Double?)
        -> (maxSeconds: Double, silenceSeconds: Double) {
        (clamp(maxSeconds, default: defaultMaxSeconds, to: maxSecondsRange),
         clamp(silenceSeconds, default: defaultSilenceSeconds, to: silenceSecondsRange))
    }

    static func clamp(_ value: Double?, default fallback: Double, to range: ClosedRange<Double>) -> Double {
        guard let value, !value.isNaN else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}
