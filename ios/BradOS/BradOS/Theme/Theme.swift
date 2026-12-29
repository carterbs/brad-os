import SwiftUI
import UIKit
import BradOSCore

// MARK: - Stereo Design System
// A cool, flat iPhone system built on shared Stereo tokens.

struct Theme {
    // MARK: - Background Colors
    struct Background {
        static let deep = ThemeColors.bgDeep
        static let base = ThemeColors.bgBase
        static let surface = ThemeColors.bgSurface
        static let panel = ThemeColors.panel
        static let highlight = ThemeColors.highlight
    }

    // MARK: - Semantic Text Colors
    static let textPrimary = ThemeColors.textPrimary
    static let textSecondary = ThemeColors.textSecondary
    static let textTertiary = ThemeColors.textTertiary
    static let onPanel = ThemeColors.onPanel
    static let decorativeMuted = ThemeColors.decorativeMuted
    static let textDisabled = ThemeColors.textDisabled
    static let textOnAccent = ThemeColors.onAction

    // MARK: - Strokes & Dividers
    static let strokeSubtle = ThemeColors.divider
    static let strokeMedium = ThemeColors.controlEdge
    static let divider = ThemeColors.divider
    static let controlEdge = ThemeColors.controlEdge

    // MARK: - Interactive Colors
    static let interactivePrimary = ThemeColors.action
    static let interactiveSecondary = ThemeColors.meditation
    static let marker = ThemeColors.marker
    static let markerEdge = ThemeColors.markerEdge

    // MARK: - Activity Colors
    static let lifting = ThemeColors.lifting
    static let stretch = ThemeColors.stretch
    static let meditation = ThemeColors.meditation
    static let mealPlan = ThemeColors.mealPlan
    static let cycling = ThemeColors.cycling

    // MARK: - Semantic Colors
    static let success = ThemeColors.success
    static let successFill = ThemeColors.successFill
    static let warning = ThemeColors.warning
    static let warningFill = ThemeColors.warningFill
    static let destructive = ThemeColors.danger
    static let dangerFill = ThemeColors.dangerFill
    static let info = ThemeColors.info
    static let infoFill = ThemeColors.infoFill
    static let neutral = ThemeColors.neutral
    static let neutralFill = ThemeColors.neutralFill

    // MARK: - Scrims
    static let scrim = ThemeColors.scrim
    static let scrimStandard = ThemeColors.scrim.opacity(0.18)

    // MARK: - Typography
    struct Typography {
        static let iconSM: CGFloat = 16
        static let iconMD: CGFloat = 20
        static let iconLG: CGFloat = 22
        static let iconXL: CGFloat = 40
        static let iconXXL: CGFloat = 48

        static let cardHeaderIcon: CGFloat = 20
        static let listRowIcon: CGFloat = 16
    }

    struct Font {
        private static func avenir(
            _ name: String,
            size: CGFloat,
            relativeTo style: SwiftUI.Font.TextStyle
        ) -> SwiftUI.Font {
            SwiftUI.Font.custom(name, size: size, relativeTo: style)
        }

        static let timer = avenir("AvenirNext-Medium", size: 68, relativeTo: .largeTitle).monospacedDigit()
        static let score = avenir("AvenirNext-Medium", size: 60, relativeTo: .largeTitle).monospacedDigit()
        static let screenTitle = avenir("AvenirNext-Bold", size: 34, relativeTo: .largeTitle)
        static let timerCompact = avenir("AvenirNext-DemiBold", size: 24, relativeTo: .title2).monospacedDigit()
        static let section = avenir("AvenirNext-DemiBold", size: 20, relativeTo: .title3)
        static let body = avenir("AvenirNext-Regular", size: 17, relativeTo: .body)
        static let button = avenir("AvenirNext-DemiBold", size: 17, relativeTo: .headline)
        static let entry = avenir("AvenirNext-Medium", size: 17, relativeTo: .body).monospacedDigit()
        static let detail = avenir("AvenirNext-Medium", size: 15, relativeTo: .subheadline)
        static let tab = avenir("AvenirNext-Medium", size: 14, relativeTo: .footnote)
        static let tabActive = avenir("AvenirNext-Bold", size: 14, relativeTo: .footnote)
        static let caption = avenir("AvenirNext-Medium", size: 13, relativeTo: .caption)
        static let badge = avenir("AvenirNext-DemiBold", size: 12, relativeTo: .caption2)

        // Semantic aliases for system text styles used throughout the app.
        static let largeTitle = screenTitle
        static let title = screenTitle
        static let title2 = timerCompact
        static let headline = button
        static let callout = detail
        static let subheadline = detail
        static let footnote = tab
    }

    // MARK: - Dimensions
    struct Dimensions {
        static let pageInset: CGFloat = 20
        static let groupInset: CGFloat = 16
        static let dotSM: CGFloat = 5
        static let dotMD: CGFloat = 6
        static let selectionDot: CGFloat = 6
        static let iconFrameSM: CGFloat = 20
        static let iconFrameMD: CGFloat = 32
        static let circleButtonSM: CGFloat = 56
        static let circleButtonMD: CGFloat = 80
        static let buttonHeight: CGFloat = 48
        static let inputHeight: CGFloat = 52
        static let listRowMinHeight: CGFloat = 56
        static let tabBarHeight: CGFloat = 64
        static let progressBarHeight: CGFloat = 4
        static let tapMin: CGFloat = 44
        static let setNumberWidth: CGFloat = 40
        static let previousWidth: CGFloat = 84
        static let actionWidth: CGFloat = 44
    }

    struct Tuner {
        static let intervals = 50
        static let majorEvery = 5
        static let majorHeight: CGFloat = 22
        static let minorHeight: CGFloat = 11
        static let stroke: CGFloat = 1.5
        static let markerWidth: CGFloat = 4
        static let markerHeight: CGFloat = 28
        static let height: CGFloat = 28

        static let compactIntervals = 20
        static let compactHeight: CGFloat = 12
        static let compactMajorHeight: CGFloat = 10
        static let compactMinorHeight: CGFloat = 6
        static let compactMarkerWidth: CGFloat = 3
        static let compactMarkerHeight: CGFloat = 11
    }

    // MARK: - Spacing
    struct Spacing {
        static let space1: CGFloat = 4
        static let space2: CGFloat = 8
        static let space3: CGFloat = 12
        static let space4: CGFloat = 16
        static let space5: CGFloat = 20
        static let space6: CGFloat = 24
        static let space7: CGFloat = 32
        static let space8: CGFloat = 40
    }

    // MARK: - Corner Radius
    struct CornerRadius {
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 15
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 28
    }

    // MARK: - Motion
    struct Motion {
        static let micro: Double = 0.12
        static let pressScale: CGFloat = 0.98
        static let standardSpring = Animation.spring(response: 0.32, dampingFraction: 0.86)
    }

    // MARK: - UIKit Navigation Typography
    static func configureAppearance() {
        let titleFont = scaledFont("AvenirNext-DemiBold", size: 17, relativeTo: .headline)
        let largeTitleFont = scaledFont("AvenirNext-Bold", size: 34, relativeTo: .largeTitle)
        let actionFont = scaledFont("AvenirNext-Medium", size: 17, relativeTo: .headline)
        let appearance = UINavigationBarAppearance()

        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = UIColor(Theme.Background.base)
        appearance.shadowColor = UIColor(Theme.divider)
        appearance.titleTextAttributes = [
            .font: titleFont,
            .foregroundColor: UIColor(Theme.textPrimary),
        ]
        appearance.largeTitleTextAttributes = [
            .font: largeTitleFont,
            .foregroundColor: UIColor(Theme.textPrimary),
        ]

        let navigationBar = UINavigationBar.appearance()
        navigationBar.standardAppearance = appearance
        navigationBar.compactAppearance = appearance
        navigationBar.scrollEdgeAppearance = appearance
        navigationBar.tintColor = UIColor(Theme.interactivePrimary)
        navigationBar.titleTextAttributes = [
            .font: titleFont,
            .foregroundColor: UIColor(Theme.textPrimary),
        ]
        navigationBar.largeTitleTextAttributes = [
            .font: largeTitleFont,
            .foregroundColor: UIColor(Theme.textPrimary),
        ]
        UIBarButtonItem.appearance().setTitleTextAttributes(
            [.font: actionFont, .foregroundColor: UIColor(Theme.interactivePrimary)],
            for: .normal
        )
    }

    private static func scaledFont(
        _ name: String,
        size: CGFloat,
        relativeTo textStyle: UIFont.TextStyle
    ) -> UIFont {
        let base = UIFont(name: name, size: size) ?? UIFont.preferredFont(forTextStyle: textStyle)
        return UIFontMetrics(forTextStyle: textStyle).scaledFont(for: base)
    }
}

// MARK: - Compatibility Surface Level

enum GlassLevel {
    case card
    case elevated
    case chrome
    case overlay

    var fillColor: Color {
        switch self {
        case .chrome: return Theme.Background.deep
        case .card, .elevated, .overlay: return Theme.Background.surface
        }
    }

    var strokeColor: Color {
        switch self {
        case .card: return Theme.strokeSubtle
        case .elevated, .chrome, .overlay: return Theme.strokeMedium
        }
    }

    var defaultRadius: CGFloat {
        switch self {
        case .card, .elevated: return Theme.CornerRadius.lg
        case .chrome: return Theme.CornerRadius.xxl
        case .overlay: return Theme.CornerRadius.xl
        }
    }
}

// MARK: - Shared Surface Modifiers

struct GlassCardModifier: ViewModifier {
    let level: GlassLevel
    let radius: CGFloat?
    let padding: CGFloat?

    init(level: GlassLevel = .card, radius: CGFloat? = nil, padding: CGFloat? = nil) {
        self.level = level
        self.radius = radius
        self.padding = padding
    }

    private var cornerRadius: CGFloat { radius ?? level.defaultRadius }
    private var cardPadding: CGFloat { padding ?? Theme.Spacing.space4 }

    func body(content: Content) -> some View {
        content
            .padding(cardPadding)
            .background(level.fillColor)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(level.strokeColor, lineWidth: 1)
            )
    }
}

struct StereoPanelModifier: ViewModifier {
    let padding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(Theme.Background.panel)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
    }
}

struct StereoSectionModifier: ViewModifier {
    let padding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Theme.divider)
                    .frame(height: 1)
            }
    }
}

struct StereoListGroupModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Theme.divider)
                    .frame(height: 1)
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Theme.divider)
                    .frame(height: 1)
            }
    }
}

struct StereoFieldModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Theme.Font.entry)
            .foregroundColor(Theme.textPrimary)
            .padding(.horizontal, Theme.Spacing.space3)
            .padding(.vertical, Theme.Spacing.space2)
            .frame(minHeight: Theme.Dimensions.inputHeight, alignment: .leading)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous)
                    .stroke(Theme.controlEdge, lineWidth: 1)
            )
    }
}

struct StereoFormModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(AppBackground())
            .tint(Theme.interactivePrimary)
    }
}

// MARK: - Background

struct AppBackground: View {
    var body: some View {
        Theme.Background.base.ignoresSafeArea()
    }
}

// MARK: - Button Styles

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
        configuration.label
            .font(Theme.Font.button)
            .foregroundColor(Theme.textOnAccent)
            .frame(minHeight: Theme.Dimensions.buttonHeight)
            .padding(.horizontal, Theme.Spacing.space4)
            .background(Theme.interactivePrimary)
            .clipShape(shape)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed ? Theme.Motion.pressScale : 1)
            .animation(.easeInOut(duration: Theme.Motion.micro), value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
        configuration.label
            .font(Theme.Font.button)
            .foregroundColor(Theme.textPrimary)
            .frame(minHeight: Theme.Dimensions.buttonHeight)
            .padding(.horizontal, Theme.Spacing.space4)
            .background(Theme.Background.surface)
            .clipShape(shape)
            .overlay(shape.stroke(Theme.strokeMedium, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed ? Theme.Motion.pressScale : 1)
            .animation(.easeInOut(duration: Theme.Motion.micro), value: configuration.isPressed)
    }
}

struct DestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
        configuration.label
            .font(Theme.Font.button)
            .foregroundColor(Theme.destructive)
            .frame(minHeight: Theme.Dimensions.buttonHeight)
            .padding(.horizontal, Theme.Spacing.space4)
            .background(Theme.dangerFill)
            .clipShape(shape)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed ? Theme.Motion.pressScale : 1)
            .animation(.easeInOut(duration: Theme.Motion.micro), value: configuration.isPressed)
    }
}

struct GlassPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PrimaryButtonStyle().makeBody(configuration: configuration)
    }
}

struct GlassSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SecondaryButtonStyle().makeBody(configuration: configuration)
    }
}

struct StereoCircleButtonStyle: ButtonStyle {
    let size: CGFloat

    init(size: CGFloat = Theme.Dimensions.circleButtonSM) {
        self.size = size
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(Theme.Background.surface, in: Circle())
            .overlay(Circle().stroke(Theme.strokeMedium, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed ? Theme.Motion.pressScale : 1)
            .animation(.easeInOut(duration: Theme.Motion.micro), value: configuration.isPressed)
    }
}

struct StereoPrimaryCircleButtonStyle: ButtonStyle {
    let size: CGFloat
    let color: Color

    init(size: CGFloat = Theme.Dimensions.circleButtonMD, color: Color = Theme.interactivePrimary) {
        self.size = size
        self.color = color
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(color, in: Circle())
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed ? Theme.Motion.pressScale : 1)
            .animation(.easeInOut(duration: Theme.Motion.micro), value: configuration.isPressed)
    }
}

typealias GlassCircleButtonStyle = StereoCircleButtonStyle
typealias GlassPrimaryCircleButtonStyle = StereoPrimaryCircleButtonStyle

// MARK: - View Extensions

extension View {
    func glassCard(_ level: GlassLevel = .card, radius: CGFloat? = nil, padding: CGFloat? = nil) -> some View {
        modifier(GlassCardModifier(level: level, radius: radius, padding: padding))
    }

    func stereoPanel(padding: CGFloat = Theme.Spacing.space5) -> some View {
        modifier(StereoPanelModifier(padding: padding))
    }

    func daymarkSection(padding: CGFloat = Theme.Spacing.space5) -> some View {
        modifier(StereoSectionModifier(padding: padding))
    }

    func daymarkListGroup() -> some View {
        modifier(StereoListGroupModifier())
    }

    func stereoField() -> some View {
        modifier(StereoFieldModifier())
    }

    func stereoFormChrome() -> some View {
        modifier(StereoFormModifier())
    }
}
