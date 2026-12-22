import Foundation

/// Local serving-count state for a read-only recipe ingredient preview.
public struct RecipeServingPreview: Equatable, Sendable {
    public static let assumedSourceServingCount = 4

    public var sourceServingCount: Int
    public var servingCount: Int

    public var hasValidServingCounts: Bool {
        sourceServingCount > 0 && servingCount > 0
    }

    public init(
        sourceServingCount: Int = RecipeServingPreview.assumedSourceServingCount,
        servingCount: Int? = nil
    ) {
        self.sourceServingCount = sourceServingCount
        self.servingCount = servingCount ?? sourceServingCount
    }

    /// Scales a saved quantity without changing the recipe's stored value.
    public func scaledQuantity(_ quantity: Double?) -> Double? {
        guard hasValidServingCounts,
              let quantity,
              quantity.isFinite,
              quantity >= 0 else {
            return nil
        }

        let scaledQuantity = quantity / Double(sourceServingCount) * Double(servingCount)
        return scaledQuantity.isFinite ? scaledQuantity : nil
    }

    /// Formats a scaled quantity and keeps its saved unit without converting it.
    public func formattedAmount(quantity: Double?, unit: String?) -> String? {
        guard let scaledQuantity = scaledQuantity(quantity) else { return nil }

        let amount = Self.formatQuantity(scaledQuantity)
        guard let unit, !unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return amount
        }

        return "\(amount) \(Self.displayUnit(unit, quantity: scaledQuantity))"
    }

    private static func formatQuantity(_ quantity: Double) -> String {
        let whole = floor(quantity)
        let fraction = quantity - whole

        if fraction < 0.015 && (whole > 0 || quantity == 0) {
            return formatWhole(whole)
        }
        if 1 - fraction < 0.015 {
            return formatWhole(whole + 1)
        }

        let commonFractions: [(numerator: Int, denominator: Int, text: String)] = [
            (1, 8, "1/8"),
            (1, 4, "1/4"),
            (1, 3, "1/3"),
            (3, 8, "3/8"),
            (1, 2, "1/2"),
            (5, 8, "5/8"),
            (2, 3, "2/3"),
            (3, 4, "3/4"),
            (7, 8, "7/8")
        ]
        let nearestFraction = commonFractions.min {
            abs(fraction - Double($0.numerator) / Double($0.denominator))
                < abs(fraction - Double($1.numerator) / Double($1.denominator))
        }

        if let nearestFraction,
           abs(fraction - Double(nearestFraction.numerator) / Double(nearestFraction.denominator)) < 0.015 {
            if whole == 0 {
                return nearestFraction.text
            }
            return "\(formatWhole(whole)) \(nearestFraction.text)"
        }

        return formatDecimal(quantity)
    }

    private static func formatDecimal(_ quantity: Double) -> String {
        let rounded: Double
        if quantity <= Double.greatestFiniteMagnitude / 100 {
            rounded = (quantity * 100).rounded() / 100
        } else {
            rounded = quantity
        }
        let formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), rounded)
        return formatted
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
    }

    private static func formatWhole(_ quantity: Double) -> String {
        if let integer = Int(exactly: quantity) {
            return String(integer)
        }
        return String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), quantity)
    }

    private static func displayUnit(_ unit: String, quantity: Double) -> String {
        let unitForms: [(singular: String, plural: String)] = [
            ("cup", "cups"),
            ("tablespoon", "tablespoons"),
            ("teaspoon", "teaspoons"),
            ("ounce", "ounces"),
            ("pound", "pounds"),
            ("clove", "cloves"),
            ("can", "cans"),
            ("slice", "slices"),
            ("piece", "pieces"),
            ("package", "packages")
        ]
        let normalizedUnit = unit.lowercased()

        guard let forms = unitForms.first(where: {
            $0.singular == normalizedUnit || $0.plural == normalizedUnit
        }) else {
            return unit
        }

        return quantity > 1.015 ? forms.plural : forms.singular
    }
}
