import SwiftUI
import BradOSCore

/// Presentation metadata for one selectable chart time range.
struct ChartRangeOption<Value: Hashable>: Identifiable, Equatable {
    let value: Value
    let compactTitle: String
    let accessibilityLabel: String

    var id: Value { value }

    func accessibilityIdentifier(controlIdentifier: String) -> String {
        "\(controlIdentifier).\(compactTitle)"
    }
}

/// Shared visible and spoken range labels for every history chart.
enum ChartRangePresentation {
    static let controlAccessibilityLabel = "Time range"

    static func options(for ranges: [HealthChartRange]) -> [ChartRangeOption<HealthChartRange>] {
        ranges.map { range in
            ChartRangeOption(
                value: range,
                compactTitle: range.rawValue,
                accessibilityLabel: accessibilityLabel(for: range)
            )
        }
    }

    static func options(for ranges: [WeightChartRange]) -> [ChartRangeOption<WeightChartRange>] {
        ranges.map { range in
            ChartRangeOption(
                value: range,
                compactTitle: range.rawValue,
                accessibilityLabel: accessibilityLabel(for: range)
            )
        }
    }

    static func options(for ranges: [HealthTimeRange]) -> [ChartRangeOption<HealthTimeRange>] {
        ranges.map { range in
            ChartRangeOption(
                value: range,
                compactTitle: range.title,
                accessibilityLabel: accessibilityLabel(for: range)
            )
        }
    }

    private static func accessibilityLabel(for range: HealthChartRange) -> String {
        switch range {
        case .oneWeek: return "1 week"
        case .twoWeeks: return "2 weeks"
        case .oneMonth: return "1 month"
        case .sixMonths: return "6 months"
        case .oneYear: return "1 year"
        }
    }

    private static func accessibilityLabel(for range: WeightChartRange) -> String {
        switch range {
        case .oneWeek: return "1 week"
        case .twoWeeks: return "2 weeks"
        case .oneMonth: return "1 month"
        case .sixMonths: return "6 months"
        case .oneYear: return "1 year"
        }
    }

    private static func accessibilityLabel(for range: HealthTimeRange) -> String {
        switch range {
        case .oneWeek: return "1 week"
        case .oneMonth: return "1 month"
        case .threeMonths: return "3 months"
        case .sixMonths: return "6 months"
        case .oneYear: return "1 year"
        }
    }
}

/// A row produced by the wrapping range layout, preserving every item's width.
struct ChartRangeFlowRow: Equatable, Sendable {
    let indices: [Int]
    let widths: [CGFloat]
    let itemSpacing: CGFloat
    let height: CGFloat

    var width: CGFloat {
        widths.reduce(0, +) + CGFloat(max(widths.count - 1, 0)) * itemSpacing
    }
}

/// Pure row packing for chart range controls so labels are never compressed.
enum ChartRangeFlow {
    static func rows(
        itemSizes: [CGSize],
        maxWidth: CGFloat,
        itemSpacing: CGFloat
    ) -> [ChartRangeFlowRow] {
        guard !itemSizes.isEmpty else { return [] }
        let limit = max(maxWidth, 0)
        var rows: [ChartRangeFlowRow] = []
        var current = RowBuilder(itemSpacing: itemSpacing)

        for (index, size) in itemSizes.enumerated() {
            let candidateWidth = current.isEmpty
                ? size.width
                : current.width + itemSpacing + size.width
            if !current.isEmpty, candidateWidth > limit {
                rows.append(current.finish())
                current = RowBuilder(itemSpacing: itemSpacing)
            }
            current.add(index: index, width: size.width, height: size.height)
        }
        if !current.isEmpty {
            rows.append(current.finish())
        }
        return rows
    }

    static func totalHeight(rows: [ChartRangeFlowRow], rowSpacing: CGFloat) -> CGFloat {
        let contentHeight = rows.reduce(CGFloat.zero) { $0 + $1.height }
        return contentHeight + CGFloat(max(rows.count - 1, 0)) * rowSpacing
    }

    private struct RowBuilder {
        let itemSpacing: CGFloat
        var indices: [Int] = []
        var widths: [CGFloat] = []
        var height: CGFloat = 0

        var isEmpty: Bool { indices.isEmpty }

        var width: CGFloat {
            widths.reduce(0, +) + CGFloat(max(widths.count - 1, 0)) * itemSpacing
        }

        mutating func add(index: Int, width itemWidth: CGFloat, height itemHeight: CGFloat) {
            indices.append(index)
            widths.append(itemWidth)
            height = max(height, itemHeight)
        }

        func finish() -> ChartRangeFlowRow {
            ChartRangeFlowRow(
                indices: indices,
                widths: widths,
                itemSpacing: itemSpacing,
                height: height
            )
        }
    }
}

/// Wrapping layout used by chart range controls. It measures each pill at its
/// intrinsic size and wraps to additional rows rather than compressing text.
struct ChartRangeFlowLayout: Layout {
    let itemSpacing: CGFloat
    let rowSpacing: CGFloat

    init(
        itemSpacing: CGFloat = Theme.Spacing.space1,
        rowSpacing: CGFloat = Theme.Spacing.space2
    ) {
        self.itemSpacing = itemSpacing
        self.rowSpacing = rowSpacing
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let rows = ChartRangeFlow.rows(
            itemSizes: sizes,
            maxWidth: proposal.width ?? .infinity,
            itemSpacing: itemSpacing
        )
        let width = rows.map(\.width).max() ?? 0
        let height = ChartRangeFlow.totalHeight(rows: rows, rowSpacing: rowSpacing)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let rows = ChartRangeFlow.rows(
            itemSizes: sizes,
            maxWidth: bounds.width,
            itemSpacing: itemSpacing
        )
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for (offset, index) in row.indices.enumerated() {
                let size = CGSize(width: row.widths[offset], height: sizes[index].height)
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(size)
                )
                x += row.widths[offset] + itemSpacing
            }
            y += row.height + rowSpacing
        }
    }
}

/// Shared time-range pills for chart headers and the Health explorer.
struct ChartRangeSelector<Value: Hashable>: View {
    let options: [ChartRangeOption<Value>]
    let selected: Value
    let controlIdentifier: String
    let onSelect: (Value) -> Void

    var body: some View {
        ChartRangeFlowLayout {
            ForEach(options) { option in
                FilterChip(
                    title: option.compactTitle,
                    isSelected: option.value == selected,
                    accessibilityLabel: option.accessibilityLabel,
                    accessibilityIdentifier: option.accessibilityIdentifier(
                        controlIdentifier: controlIdentifier
                    )
                ) {
                    onSelect(option.value)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ChartRangePresentation.controlAccessibilityLabel)
        .accessibilityIdentifier(controlIdentifier)
    }
}

/// Header arrangement that keeps range controls from competing with the chart title.
enum ChartRangeHeaderLayout: Equatable, Sendable {
    case inline
    case stacked

    static func mode(isRegularWidth: Bool, isAccessibilitySize: Bool) -> ChartRangeHeaderLayout {
        guard !isAccessibilitySize else { return .stacked }
        return isRegularWidth ? .inline : .stacked
    }
}

/// Chart title plus range pills that stack instead of compressing controls.
struct ChartRangeHeader<Value: Hashable>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let title: String
    let options: [ChartRangeOption<Value>]
    let selected: Value
    let controlIdentifier: String
    let onSelect: (Value) -> Void

    private var layoutMode: ChartRangeHeaderLayout {
        ChartRangeHeaderLayout.mode(
            isRegularWidth: horizontalSizeClass == .regular,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

    var body: some View {
        Group {
            switch layoutMode {
            case .inline:
                HStack(alignment: .center, spacing: Theme.Spacing.space3) {
                    titleLabel
                    Spacer(minLength: Theme.Spacing.space2)
                    selector
                        .fixedSize(horizontal: true, vertical: true)
                }
            case .stacked:
                VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                    titleLabel
                    selector
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleLabel: some View {
        Text(title)
            .font(Theme.Font.section)
            .foregroundColor(Theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private var selector: some View {
        ChartRangeSelector(
            options: options,
            selected: selected,
            controlIdentifier: controlIdentifier,
            onSelect: onSelect
        )
    }
}
