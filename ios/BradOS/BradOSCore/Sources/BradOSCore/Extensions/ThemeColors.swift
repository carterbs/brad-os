import SwiftUI

// MARK: - Color Hex Initializer

public extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (1, 1, 1, 0)
        }

        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

// MARK: - Stereo Palette

/// Canonical iPhone Stereo palette. Widgets and Live Activities use
/// `ExtensionThemeColors` so shared app tokens cannot restyle extension surfaces.
public enum ThemeColors {
    public static let bgDeepHex = "E5EDF3"
    public static let bgBaseHex = "F1F4F7"
    public static let bgSurfaceHex = "FFFFFF"
    public static let panelHex = "D1E3F0"

    public static let inkHex = "263E56"
    public static let textSecondaryHex = "475E73"
    public static let textTertiaryHex = "53687B"
    public static let onPanelHex = "415B73"
    public static let decorativeMutedHex = "93A8BB"
    public static let textDisabledHex = "53687B"

    public static let actionHex = "395E80"
    public static let onActionHex = "FFFFFF"
    public static let markerHex = "FF633D"
    public static let markerEdgeHex = "A6391A"
    public static let dividerHex = "CED9E2"
    public static let controlEdgeHex = "637C92"

    public static let successHex = "215F56"
    public static let successFillHex = "D4E9E6"
    public static let warningHex = "784408"
    public static let warningFillHex = "FFEACB"
    public static let dangerHex = "993449"
    public static let dangerFillHex = "FCE1E6"
    public static let infoHex = "305A82"
    public static let infoFillHex = "DFEBF7"
    public static let neutralHex = "42586D"
    public static let neutralFillHex = "DFE7EE"
    public static let scrimHex = "132638"

    public static let liftingHex = "395E80"
    public static let stretchHex = "2A635F"
    public static let meditationHex = "5C517D"
    public static let mealPlanHex = "325777"
    public static let cyclingHex = "83442D"

    public static let bgDeep = Color(hex: bgDeepHex)
    public static let bgBase = Color(hex: bgBaseHex)
    public static let bgSurface = Color(hex: bgSurfaceHex)
    public static let panel = Color(hex: panelHex)
    public static let ink = Color(hex: inkHex)
    public static let textPrimary = ink
    public static let textSecondary = Color(hex: textSecondaryHex)
    public static let mutedInk = textSecondary
    public static let textTertiary = Color(hex: textTertiaryHex)
    public static let onPanel = Color(hex: onPanelHex)
    public static let decorativeMuted = Color(hex: decorativeMutedHex)
    public static let textDisabled = Color(hex: textDisabledHex)

    public static let highlightHex = actionHex
    public static let highlight = Color(hex: highlightHex)
    public static let action = highlight
    public static let onAction = Color(hex: onActionHex)
    public static let marker = Color(hex: markerHex)
    public static let markerEdge = Color(hex: markerEdgeHex)
    public static let divider = Color(hex: dividerHex)
    public static let controlEdge = Color(hex: controlEdgeHex)
    public static let scrim = Color(hex: scrimHex)

    public static let success = Color(hex: successHex)
    public static let successFill = Color(hex: successFillHex)
    public static let warning = Color(hex: warningHex)
    public static let warningFill = Color(hex: warningFillHex)
    public static let danger = Color(hex: dangerHex)
    public static let dangerFill = Color(hex: dangerFillHex)
    public static let info = Color(hex: infoHex)
    public static let infoFill = Color(hex: infoFillHex)
    public static let neutral = Color(hex: neutralHex)
    public static let neutralFill = Color(hex: neutralFillHex)

    public static let lifting = Color(hex: liftingHex)
    public static let stretch = Color(hex: stretchHex)
    public static let meditation = Color(hex: meditationHex)
    public static let mealPlan = Color(hex: mealPlanHex)
    public static let cycling = Color(hex: cyclingHex)
}

// MARK: - Frozen Extension Palette

/// Daymark values retained for the meal widget and lifting Live Activity.
/// Keep these decoupled from iPhone Stereo tokens unless extension artwork changes.
public enum ExtensionThemeColors {
    public static let bgDeepHex = "EFEAE0"
    public static let bgBaseHex = "F7F3EC"
    public static let bgSurfaceHex = "FFFCF6"
    public static let inkHex = "26302D"
    public static let textSecondaryHex = "555B55"
    public static let textTertiaryHex = "606660"
    public static let highlightHex = "3E5462"
    public static let dividerHex = "DED6CA"
    public static let successHex = "34D399"
    public static let liftingHex = "8C6A4B"
    public static let mealPlanHex = "C66B4E"

    public static let bgDeep = Color(hex: bgDeepHex)
    public static let bgBase = Color(hex: bgBaseHex)
    public static let bgSurface = Color(hex: bgSurfaceHex)
    public static let ink = Color(hex: inkHex)
    public static let textPrimary = ink
    public static let textSecondary = Color(hex: textSecondaryHex)
    public static let textTertiary = Color(hex: textTertiaryHex)
    public static let decorativeMuted = Color(hex: "8A989A")
    public static let highlight = Color(hex: highlightHex)
    public static let divider = Color(hex: dividerHex)
    public static let success = Color(hex: successHex)
    public static let lifting = Color(hex: liftingHex)
    public static let stretch = Color(hex: "55705B")
    public static let meditation = Color(hex: "8A6C92")
    public static let mealPlan = Color(hex: mealPlanHex)
    public static let cycling = Color(hex: "C69140")
}
