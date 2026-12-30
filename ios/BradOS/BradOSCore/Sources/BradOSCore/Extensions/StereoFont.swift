import SwiftUI

/// Scalable Stereo text roles shared by the iPhone app and its meal widget.
public enum StereoFont {
    private static func avenir(
        _ name: String,
        size: CGFloat,
        relativeTo style: SwiftUI.Font.TextStyle
    ) -> SwiftUI.Font {
        SwiftUI.Font.custom(name, size: size, relativeTo: style)
    }

    public static let timer = avenir("AvenirNext-Medium", size: 68, relativeTo: .largeTitle).monospacedDigit()
    public static let score = avenir("AvenirNext-Medium", size: 60, relativeTo: .largeTitle).monospacedDigit()
    public static let screenTitle = avenir("AvenirNext-Bold", size: 34, relativeTo: .largeTitle)
    public static let timerCompact = avenir("AvenirNext-DemiBold", size: 24, relativeTo: .title2).monospacedDigit()
    public static let section = avenir("AvenirNext-DemiBold", size: 20, relativeTo: .title3)
    public static let body = avenir("AvenirNext-Regular", size: 17, relativeTo: .body)
    public static let button = avenir("AvenirNext-DemiBold", size: 17, relativeTo: .headline)
    public static let entry = avenir("AvenirNext-Medium", size: 17, relativeTo: .body).monospacedDigit()
    public static let detail = avenir("AvenirNext-Medium", size: 15, relativeTo: .subheadline)
    public static let tab = avenir("AvenirNext-Medium", size: 14, relativeTo: .footnote)
    public static let tabActive = avenir("AvenirNext-Bold", size: 14, relativeTo: .footnote)
    public static let caption = avenir("AvenirNext-Medium", size: 13, relativeTo: .caption)
    public static let badge = avenir("AvenirNext-DemiBold", size: 12, relativeTo: .caption2)

    // Semantic aliases for system text styles used throughout the app.
    public static let largeTitle = screenTitle
    public static let title = screenTitle
    public static let title2 = timerCompact
    public static let headline = button
    public static let callout = detail
    public static let subheadline = detail
    public static let footnote = tab
}
