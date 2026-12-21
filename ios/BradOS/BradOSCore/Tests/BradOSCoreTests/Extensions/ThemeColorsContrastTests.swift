import Foundation
import Testing
@testable import BradOSCore

@Suite("Daymark theme contrast")
struct ThemeColorsContrastTests {
    @Test("Text roles meet normal-text contrast on pilot surfaces")
    func textRolesMeetContrastOnPilotSurfaces() {
        let canvas = ThemeColors.bgBaseHex
        let changedMealSurface = composite(
            ThemeColors.successHex,
            opacity: 0.15,
            over: canvas
        )
        let surfaces = [
            ("canvas", canvas),
            ("inset", ThemeColors.bgSurfaceHex),
            ("changed meal row", changedMealSurface),
        ]
        let textRoles = [
            ("secondary", ThemeColors.textSecondaryHex),
            ("tertiary", ThemeColors.textTertiaryHex),
        ]

        for (role, foreground) in textRoles {
            for (surface, background) in surfaces {
                #expect(
                    contrastRatio(foreground, on: background) >= 4.5,
                    "Daymark \(role) text must meet 4.5:1 contrast on the \(surface) surface."
                )
            }
        }

        #expect(
            contrastRatio(ThemeColors.textSecondaryHex, on: ThemeColors.bgSurfaceHex) >= 4.5,
            "Widget secondary text must meet 4.5:1 contrast on its surface."
        )
    }

    @Test("Neutral status text remains readable on its tinted badge")
    func neutralStatusTextMeetsContrastOnTintedBadge() {
        let badgeSurface = composite(
            ThemeColors.textSecondaryHex,
            opacity: 0.2,
            over: ThemeColors.bgBaseHex
        )

        #expect(
            contrastRatio(ThemeColors.textSecondaryHex, on: badgeSurface) >= 4.5,
            "Neutral status text must meet 4.5:1 contrast on its tinted badge."
        )
    }

    private func contrastRatio(_ foreground: String, on background: String) -> Double {
        let foregroundLuminance = relativeLuminance(foreground)
        let backgroundLuminance = relativeLuminance(background)
        let lighter = max(foregroundLuminance, backgroundLuminance)
        let darker = min(foregroundLuminance, backgroundLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    private func relativeLuminance(_ hex: String) -> Double {
        let channels = rgbComponents(hex).map { component -> Double in
            let normalized = component / 255
            if normalized <= 0.04045 {
                return normalized / 12.92
            }
            return pow((normalized + 0.055) / 1.055, 2.4)
        }

        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }

    private func composite(_ foreground: String, opacity: Double, over background: String) -> String {
        let foregroundComponents = rgbComponents(foreground)
        let backgroundComponents = rgbComponents(background)
        let renderedComponents = zip(foregroundComponents, backgroundComponents).map { foreground, background in
            Int((foreground * opacity + background * (1 - opacity)).rounded())
        }

        return renderedComponents.map { String(format: "%02X", $0) }.joined()
    }

    private func rgbComponents(_ hex: String) -> [Double] {
        (0..<3).map { index in
            let start = hex.index(hex.startIndex, offsetBy: index * 2)
            let end = hex.index(start, offsetBy: 2)
            return Double(Int(hex[start..<end], radix: 16) ?? 0)
        }
    }
}
