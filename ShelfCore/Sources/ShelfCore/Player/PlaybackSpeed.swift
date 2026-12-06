import Foundation

/// The speeds the player accepts.
public enum PlaybackSpeed {
    public static let range: ClosedRange<Double> = 0.5...3.0
    public static let step = 0.05

    /// The nearest allowed speed: on a step, inside the range, and 1 for
    /// anything that is not a number.
    public static func clamp(_ speed: Double) -> Double {
        guard speed.isFinite else { return 1 }
        let stepped = (speed / step).rounded() * step
        return min(max(stepped, range.lowerBound), range.upperBound)
    }
}
