import SwiftUI
import BradOSCore

/// Each placeholder uses the same font metrics as its eventual content, including
/// at accessibility sizes. Only the contents fade on arrival, never the layout.
struct TodaySchedulePlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Text("Tomorrow")
                .font(Theme.Font.headline)
            HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                Image(systemName: "circle.fill")
                    .frame(width: Theme.Dimensions.iconFrameSM)
                VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                    Text("Upcoming workout").font(Theme.Font.headline)
                    Text("Week 12").font(Theme.Font.caption)
                    Text("Open workout").font(Theme.Font.detail)
                }
                Spacer(minLength: Theme.Spacing.space2)
                Text("Scheduled").font(Theme.Font.caption)
            }
            .frame(minHeight: Theme.Dimensions.tapMin)
        }
        .foregroundStyle(Theme.textSecondary)
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading upcoming workouts")
        .accessibilityIdentifier("today.nextLoading")
    }
}

struct TodayMealsPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Meal Plan").font(Theme.Font.section)
            Group {
                Text("Wednesday").font(Theme.Font.section)
                ForEach(0..<3) { _ in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Meal").font(Theme.Font.caption)
                        Text("Today's planned meal").font(Theme.Font.body)
                    }
                    .padding(.vertical, Theme.Spacing.space1)
                }
                Text("View Plan")
                    .font(Theme.Font.button)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .redacted(reason: .placeholder)
            .accessibilityHidden(true)
        }
        .foregroundStyle(Theme.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
        .accessibilityLabel("Loading meal plan")
        .accessibilityIdentifier("today.mealsLoading")
    }
}

struct TodayCardReveal: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let loading: Bool

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .easeOut(duration: Theme.Motion.micro)) { card in
            card.opacity(loading && !reduceMotion ? 0.8 : 1)
        }
    }
}
