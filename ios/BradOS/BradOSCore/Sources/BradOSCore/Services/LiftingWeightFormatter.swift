import Foundation

/// Formats lifting weights without discarding fractional pounds.
public enum LiftingWeightFormatter {
    public static func format(_ weight: Double) -> String {
        guard weight.rounded(.towardZero) == weight else {
            return String(weight)
        }

        return String(format: "%.0f", weight)
    }
}
