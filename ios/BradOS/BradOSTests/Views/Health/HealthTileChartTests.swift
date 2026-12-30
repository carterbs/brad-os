import SwiftUI
import Testing
@testable import Brad_OS

@Suite("Compact Health tile chart geometry")
struct HealthTileChartTests {
    private let start = Date(timeIntervalSince1970: 0)

    @Test("A missing day breaks the path and partial observations keep their own markers")
    func brokenTrend() {
        let plot = chart([
            HealthChartPlotPoint(id: "a", date: start, value: 20),
            HealthChartPlotPoint(id: "b", date: day(1), value: 10),
            HealthChartPlotPoint(id: "c", date: day(3), value: 15, coverage: .partial)
        ], style: .lineWithPoints)
        #expect(plot.lines.boundingRect.maxX < 40)
        #expect(plot.partial.boundingRect.midX > 70)
        #expect(plot.primary.boundingRect.width > 20)
    }

    @Test("A known zero has a marker at the baseline and bars use their calendar slot")
    func bars() {
        let plot = chart([
            HealthChartPlotPoint(id: "zero", date: start, value: 0, coverage: .partial),
            HealthChartPlotPoint(id: "high", date: day(2), value: 100)
        ], style: .bar)
        #expect(abs(plot.primary.boundingRect.midX - 62.5) < 0.01)
        #expect(abs(plot.primary.boundingRect.width - 18) < 0.01)
        #expect(plot.partial.boundingRect.midY == plot.primary.boundingRect.maxY)
        #expect(plot.partial.boundingRect.maxY <= 48)
        #expect(chart([], style: .bar).primary.isEmpty)
    }

    private func day(_ offset: Int) -> Date {
        start.addingTimeInterval(Double(offset) * 86_400)
    }

    private func chart(_ points: [HealthChartPlotPoint], style: HealthChartStyle) -> HealthTilePlot {
        HealthTilePlot(
            points: points, style: style, bucket: .day, timeZone: .gmt,
            domain: start...day(4), size: CGSize(width: 100, height: 48)
        )
    }
}
