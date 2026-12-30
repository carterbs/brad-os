import CoreGraphics
import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Chart range selector presentation")
struct ChartRangeSelectorPresentationTests {
    @Test("health chart ranges keep compact units and full accessibility labels")
    func healthChartRangeOptions() {
        let options = ChartRangePresentation.options(for: HealthChartRange.allCases)

        #expect(options.map(\.compactTitle) == ["1W", "2W", "1M", "6M", "1Y"])
        #expect(options.map(\.accessibilityLabel) == [
            "1 week", "2 weeks", "1 month", "6 months", "1 year",
        ])
        #expect(options.map(\.value) == HealthChartRange.allCases)
        #expect(Set(options.map(\.compactTitle)).count == options.count)
    }

    @Test("weight chart ranges match the shared compact and accessibility labels")
    func weightChartRangeOptions() {
        let options = ChartRangePresentation.options(for: WeightChartRange.allCases)

        #expect(options.map(\.compactTitle) == ["1W", "2W", "1M", "6M", "1Y"])
        #expect(options.map(\.accessibilityLabel) == [
            "1 week", "2 weeks", "1 month", "6 months", "1 year",
        ])
        #expect(options.map(\.value) == WeightChartRange.allCases)
    }

    @Test("health explorer ranges use three months instead of two weeks")
    func healthTimeRangeOptions() {
        let options = ChartRangePresentation.options(for: HealthTimeRange.allCases)

        #expect(options.map(\.compactTitle) == ["1W", "1M", "3M", "6M", "1Y"])
        #expect(options.map(\.accessibilityLabel) == [
            "1 week", "1 month", "3 months", "6 months", "1 year",
        ])
        #expect(options.map(\.value) == HealthTimeRange.allCases)
    }

    @Test("controls expose stable grouped accessibility metadata")
    func accessibilityMetadata() {
        let options = ChartRangePresentation.options(for: HealthChartRange.allCases)

        #expect(ChartRangePresentation.controlAccessibilityLabel == "Time range")
        #expect(
            options.map { $0.accessibilityIdentifier(controlIdentifier: "health.sleepHistory.range") }
            == [
                "health.sleepHistory.range.1W",
                "health.sleepHistory.range.2W",
                "health.sleepHistory.range.1M",
                "health.sleepHistory.range.6M",
                "health.sleepHistory.range.1Y",
            ]
        )
    }
}

@Suite("Chart range wrapping layout")
struct ChartRangeLayoutTests {
    private let normalPill = CGSize(width: 44, height: 44)

    @Test("five compact pills fit in one row at phone width without compression")
    func compactPillsFitOneRow() {
        let sizes = Array(repeating: normalPill, count: 5)
        let rows = ChartRangeFlow.rows(itemSizes: sizes, maxWidth: 335, itemSpacing: 4)

        #expect(rows.count == 1)
        #expect(rows[0].indices == [0, 1, 2, 3, 4])
        #expect(rows[0].widths == [44, 44, 44, 44, 44])
        #expect(rows[0].width == 236)
        #expect(rows[0].height == 44)
    }

    @Test("narrow widths wrap controls instead of shrinking their labels")
    func narrowWidthsWrapWithoutCompression() {
        let sizes = Array(repeating: normalPill, count: 5)
        let rows = ChartRangeFlow.rows(itemSizes: sizes, maxWidth: 140, itemSpacing: 4)

        #expect(rows.map(\.indices) == [[0, 1, 2], [3, 4]])
        #expect(rows.flatMap { $0.widths } == [44, 44, 44, 44, 44])
        #expect(rows.allSatisfy { $0.width <= 140 })
        #expect(rows.map(\.width) == [140, 92])
    }

    @Test("accessibility-sized labels wrap across rows without losing range values")
    func accessibilitySizesWrap() {
        let sizes = [
            CGSize(width: 96, height: 56),
            CGSize(width: 92, height: 56),
            CGSize(width: 100, height: 56),
            CGSize(width: 88, height: 56),
            CGSize(width: 84, height: 56),
        ]
        let rows = ChartRangeFlow.rows(itemSizes: sizes, maxWidth: 300, itemSpacing: 8)

        #expect(rows.map(\.indices) == [[0, 1], [2, 3, 4]])
        #expect(rows.flatMap { $0.widths } == [96, 92, 100, 88, 84])
        #expect(rows.allSatisfy { $0.width <= 300 })
        #expect(rows.map(\.height) == [56, 56])
    }

    @Test("an oversized control stays intact on its own row")
    func oversizedControlStaysIntact() {
        let rows = ChartRangeFlow.rows(
            itemSizes: [CGSize(width: 120, height: 48)],
            maxWidth: 80,
            itemSpacing: 4
        )

        #expect(rows.count == 1)
        #expect(rows[0].indices == [0])
        #expect(rows[0].widths == [120])
        #expect(rows[0].height == 48)
    }

    @Test("row height includes spacing only between rows")
    func rowHeight() {
        let rows = [
            ChartRangeFlowRow(indices: [0, 1], widths: [44, 44], itemSpacing: 4, height: 44),
            ChartRangeFlowRow(indices: [2, 3, 4], widths: [44, 44, 44], itemSpacing: 4, height: 52),
        ]

        #expect(ChartRangeFlow.totalHeight(rows: rows, rowSpacing: 8) == 104)
        #expect(ChartRangeFlow.totalHeight(rows: [], rowSpacing: 8) == 0)
        #expect(ChartRangeFlow.rows(itemSizes: [], maxWidth: 335, itemSpacing: 4).isEmpty)
    }

    @Test("chart headers stack on compact widths and accessibility sizes")
    func headerLayoutMode() {
        #expect(ChartRangeHeaderLayout.mode(isRegularWidth: false, isAccessibilitySize: false) == .stacked)
        #expect(ChartRangeHeaderLayout.mode(isRegularWidth: true, isAccessibilitySize: false) == .inline)
        #expect(ChartRangeHeaderLayout.mode(isRegularWidth: true, isAccessibilitySize: true) == .stacked)
        #expect(ChartRangeHeaderLayout.mode(isRegularWidth: false, isAccessibilitySize: true) == .stacked)
    }
}
