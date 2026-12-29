import Foundation
import Testing
@testable import BradOSCore

@Suite("Stereo theme contrast")
struct ThemeColorsContrastTests {
    @Test("Shared Stereo tokens match the design reference")
    func sharedTokensMatchDesignReference() {
        let expected = [
            "canvas": ("F1F4F7", ThemeColors.bgBaseHex),
            "inset": ("FFFFFF", ThemeColors.bgSurfaceHex),
            "deep": ("E5EDF3", ThemeColors.bgDeepHex),
            "panel": ("D1E3F0", ThemeColors.panelHex),
            "ink": ("263E56", ThemeColors.inkHex),
            "secondary": ("475E73", ThemeColors.textSecondaryHex),
            "muted": ("53687B", ThemeColors.textTertiaryHex),
            "onPanel": ("415B73", ThemeColors.onPanelHex),
            "action": ("395E80", ThemeColors.actionHex),
            "onAction": ("FFFFFF", ThemeColors.onActionHex),
            "marker": ("FF633D", ThemeColors.markerHex),
            "markerEdge": ("A6391A", ThemeColors.markerEdgeHex),
            "divider": ("CED9E2", ThemeColors.dividerHex),
            "controlEdge": ("637C92", ThemeColors.controlEdgeHex),
            "decorative": ("93A8BB", ThemeColors.decorativeMutedHex),
            "success": ("215F56", ThemeColors.successHex),
            "successFill": ("D4E9E6", ThemeColors.successFillHex),
            "warning": ("784408", ThemeColors.warningHex),
            "warningFill": ("FFEACB", ThemeColors.warningFillHex),
            "danger": ("993449", ThemeColors.dangerHex),
            "dangerFill": ("FCE1E6", ThemeColors.dangerFillHex),
            "info": ("305A82", ThemeColors.infoHex),
            "infoFill": ("DFEBF7", ThemeColors.infoFillHex),
            "neutral": ("42586D", ThemeColors.neutralHex),
            "neutralFill": ("DFE7EE", ThemeColors.neutralFillHex),
            "scrim": ("132638", ThemeColors.scrimHex),
            "lifting": ("395E80", ThemeColors.liftingHex),
            "stretch": ("2A635F", ThemeColors.stretchHex),
            "meditation": ("5C517D", ThemeColors.meditationHex),
            "mealPlan": ("325777", ThemeColors.mealPlanHex),
            "cycling": ("83442D", ThemeColors.cyclingHex),
        ]

        for (role, values) in expected {
            #expect(values.1 == values.0, "Stereo \(role) must use #\(values.0).")
        }
        #expect(ThemeColors.highlightHex == ThemeColors.actionHex)
        #expect(ThemeColors.textDisabledHex == ThemeColors.textTertiaryHex)
    }

    @Test("Declared text roles meet normal-text contrast on rendered surfaces")
    func textRolesMeetContrastOnRenderedSurfaces() {
        let palette = stereoPalette
        let rolesBySurface = [
            "canvas": [
                "ink", "secondary", "muted", "action", "success", "warning",
                "danger", "info", "neutral", "lifting", "stretch",
                "meditation", "mealPlan", "cycling",
            ],
            "inset": [
                "ink", "secondary", "muted", "action", "success", "warning",
                "danger", "info", "neutral",
            ],
            "deep": ["ink", "secondary", "muted", "action"],
            "panel": ["ink", "onPanel", "action", "success", "warning", "danger", "info"],
            "action": ["onAction"],
            "success": ["onAction"],
            "danger": ["onAction"],
            "successFill": ["success", "ink", "secondary"],
            "warningFill": ["warning", "ink", "secondary"],
            "dangerFill": ["danger", "ink", "secondary"],
            "neutralFill": ["neutral", "ink", "secondary"],
            "infoFill": ["info", "ink", "secondary"],
        ]

        let pairCount = rolesBySurface.values.reduce(0) { $0 + $1.count }
        #expect(pairCount == 52)

        for (surface, roles) in rolesBySurface {
            guard let background = palette[surface] else {
                Issue.record("Missing Stereo surface token: \(surface)")
                continue
            }
            for role in roles {
                guard let foreground = palette[role] else {
                    Issue.record("Missing Stereo text token: \(role)")
                    continue
                }
                #expect(
                    contrastRatio(foreground, on: background) >= 4.5,
                    "Stereo \(role) text must meet 4.5:1 contrast on \(surface)."
                )
            }
        }
    }

    @Test("Essential shapes meet 3:1 contrast")
    func essentialShapesMeetContrast() {
        let palette = stereoPalette
        let shapesBySurface = [
            "canvas": ["controlEdge", "action", "markerEdge"],
            "inset": ["controlEdge", "action", "markerEdge"],
            "panel": ["controlEdge", "action", "markerEdge"],
            "ink": ["marker"],
        ]

        let pairCount = shapesBySurface.values.reduce(0) { $0 + $1.count }
        #expect(pairCount == 10)

        for (surface, roles) in shapesBySurface {
            guard let background = palette[surface] else {
                Issue.record("Missing Stereo surface token: \(surface)")
                continue
            }
            for role in roles {
                guard let foreground = palette[role] else {
                    Issue.record("Missing Stereo shape token: \(role)")
                    continue
                }
                #expect(
                    contrastRatio(foreground, on: background) >= 3,
                    "Stereo \(role) shape must meet 3:1 contrast on \(surface)."
                )
            }
        }
    }

    @Test("Extension palette remains frozen against iPhone token changes")
    func extensionPaletteRemainsFrozen() {
        #expect(ExtensionThemeColors.bgDeepHex == "EFEAE0")
        #expect(ExtensionThemeColors.bgBaseHex == "F7F3EC")
        #expect(ExtensionThemeColors.bgSurfaceHex == "FFFCF6")
        #expect(ExtensionThemeColors.inkHex == "26302D")
        #expect(ExtensionThemeColors.textSecondaryHex == "555B55")
        #expect(ExtensionThemeColors.textTertiaryHex == "606660")
        #expect(ExtensionThemeColors.highlightHex == "3E5462")
        #expect(ExtensionThemeColors.dividerHex == "DED6CA")
        #expect(ExtensionThemeColors.successHex == "34D399")
        #expect(ExtensionThemeColors.liftingHex == "8C6A4B")
        #expect(ExtensionThemeColors.mealPlanHex == "C66B4E")
        #expect(ThemeColors.bgSurfaceHex != ExtensionThemeColors.bgSurfaceHex)
        #expect(ThemeColors.inkHex != ExtensionThemeColors.inkHex)
        #expect(ThemeColors.mealPlanHex != ExtensionThemeColors.mealPlanHex)
    }

    private var stereoPalette: [String: String] {
        [
            "canvas": ThemeColors.bgBaseHex,
            "inset": ThemeColors.bgSurfaceHex,
            "deep": ThemeColors.bgDeepHex,
            "panel": ThemeColors.panelHex,
            "ink": ThemeColors.inkHex,
            "secondary": ThemeColors.textSecondaryHex,
            "muted": ThemeColors.textTertiaryHex,
            "onPanel": ThemeColors.onPanelHex,
            "action": ThemeColors.actionHex,
            "onAction": ThemeColors.onActionHex,
            "marker": ThemeColors.markerHex,
            "markerEdge": ThemeColors.markerEdgeHex,
            "controlEdge": ThemeColors.controlEdgeHex,
            "success": ThemeColors.successHex,
            "successFill": ThemeColors.successFillHex,
            "warning": ThemeColors.warningHex,
            "warningFill": ThemeColors.warningFillHex,
            "danger": ThemeColors.dangerHex,
            "dangerFill": ThemeColors.dangerFillHex,
            "info": ThemeColors.infoHex,
            "infoFill": ThemeColors.infoFillHex,
            "neutral": ThemeColors.neutralHex,
            "neutralFill": ThemeColors.neutralFillHex,
            "lifting": ThemeColors.liftingHex,
            "stretch": ThemeColors.stretchHex,
            "meditation": ThemeColors.meditationHex,
            "mealPlan": ThemeColors.mealPlanHex,
            "cycling": ThemeColors.cyclingHex,
        ]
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

    private func rgbComponents(_ hex: String) -> [Double] {
        (0..<3).map { index in
            let start = hex.index(hex.startIndex, offsetBy: index * 2)
            let end = hex.index(start, offsetBy: 2)
            return Double(Int(hex[start..<end], radix: 16) ?? 0)
        }
    }
}
