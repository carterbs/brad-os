import SwiftUI
import BradOSCore

struct HealthCategoryPicker: View {
    @Binding var selection: HealthCategory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: Theme.Spacing.space2)],
                spacing: Theme.Spacing.space2
            ) {
                ForEach(HealthCategory.allCases) { category in
                    categoryButton(category, expanded: true)
                }
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Spacing.space1) {
                        ForEach(HealthCategory.allCases) { category in
                            categoryButton(category, expanded: false)
                                .id(category.id)
                        }
                    }
                    .padding(.horizontal, 1)
                }
                .onAppear {
                    guard selection != .overview else { return }
                    proxy.scrollTo(selection.id, anchor: .center)
                }
                .onChange(of: selection) { _, newValue in
                    withAnimation(Theme.Motion.standardSpring) {
                        proxy.scrollTo(newValue.id, anchor: .center)
                    }
                }
                .accessibilityIdentifier("health.categoryStrip")
            }
        }
    }

    private func categoryButton(_ category: HealthCategory, expanded: Bool) -> some View {
        let isSelected = selection == category
        return Button {
            withAnimation(Theme.Motion.standardSpring) {
                selection = category
            }
        } label: {
            VStack(spacing: Theme.Spacing.space1) {
                Text(category.title)
                    .font(isSelected ? Theme.Font.tabActive : Theme.Font.tab)
                    .foregroundColor(isSelected ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(expanded ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
                Circle()
                    .fill(Theme.marker)
                    .overlay(Circle().stroke(Theme.markerEdge, lineWidth: 1))
                    .frame(width: Theme.Dimensions.selectionDot, height: Theme.Dimensions.selectionDot)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Theme.Spacing.space3)
            .padding(.vertical, Theme.Spacing.space2)
            .frame(maxWidth: expanded ? .infinity : nil, minHeight: Theme.Dimensions.tapMin)
            .background(expanded && isSelected ? Theme.Background.surface : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(category.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("health.category.\(category.rawValue)")
    }
}

struct HealthRangePicker: View {
    @Binding var selection: HealthTimeRange

    var body: some View {
        ChartRangeSelector(
            options: ChartRangePresentation.options(for: HealthTimeRange.allCases),
            selected: selection,
            controlIdentifier: "health.range"
        ) { range in
            selection = range
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HealthRangeBoundsLabel: View {
    let window: HealthRangeWindow
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: Theme.Spacing.space2))
        return layout {
            Text(window.displayLabel())
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: Theme.Spacing.space2)
            }
            Text(window.timeZone.identifier)
                .font(Theme.Font.badge)
                .foregroundColor(Theme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Selected dates \(window.displayLabel()), reporting time zone \(window.timeZone.identifier)"
        )
        .accessibilityIdentifier("health.rangeBounds")
    }
}

#Preview {
    HealthExplorerControlsPreview()
}

private struct HealthExplorerControlsPreview: View {
    @State private var category = HealthCategory.overview
    @State private var range = HealthTimeRange.oneMonth

    var body: some View {
        VStack(spacing: Theme.Spacing.space4) {
            HealthCategoryPicker(selection: $category)
            HealthRangePicker(selection: $range)
            HealthRangeBoundsLabel(
                window: HealthRangeCalendar.window(
                    for: range,
                    timeZone: TimeZone(identifier: "America/New_York") ?? .gmt
                )
            )
        }
        .padding(Theme.Spacing.space5)
        .background(AppBackground().ignoresSafeArea())
    }
}
