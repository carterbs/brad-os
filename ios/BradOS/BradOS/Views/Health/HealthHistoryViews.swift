import SwiftUI
import Charts
import BradOSCore

/// Full 30-day daily movement view with explicit gaps (no interpolation).
struct DailyMovementHistoryView: View {
    @State private var viewModel = HealthHistoryViewModel()

    private var days: [(date: String, record: DailyMovementRecord?)] {
        viewModel.recentMovementDays(count: 30)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space6) {
                reportingZoneNote
                if let message = viewModel.unavailableMessage {
                    Text(message)
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .daymarkSection()
                }
                if viewModel.isLoading && viewModel.dailyMovement.isEmpty {
                    ProgressView().tint(Theme.textSecondary)
                } else {
                    movementChart
                    movementList
                }
            }
            .padding(Theme.Spacing.space5)
        }
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle("Daily Movement")
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task {
            await viewModel.load()
        }
    }

    private var reportingZoneNote: some View {
        HStack(spacing: Theme.Spacing.space2) {
            Image(systemName: "clock")
                .font(.system(.caption))
                .foregroundColor(Theme.textTertiary)
            Text("Reporting time zone: \(viewModel.reportingTimeZone.identifier)")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
            Spacer()
        }
        .daymarkSection()
    }

    private var movementChart: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Steps")
            let points = days.compactMap { entry -> (Date, Double)? in
                guard let steps = entry.record?.steps,
                      let date = HealthHistoryDates.parseDay(entry.date, timeZone: viewModel.reportingTimeZone)
                else { return nil }
                return (date, Double(steps))
            }
            if points.isEmpty {
                Text("No readable step data in the last 30 days")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .daymarkListGroup()
            } else {
                Chart {
                    ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                        BarMark(
                            x: .value("Date", point.0),
                            y: .value("Steps", point.1)
                        )
                        .foregroundStyle(Theme.interactivePrimary.opacity(0.75))
                        .cornerRadius(2)
                    }
                }
                .frame(height: 180)
                .daymarkSection()
            }
        }
    }

    private var movementList: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Walking Minutes")
            VStack(spacing: 0) {
                ForEach(Array(days.reversed().enumerated()), id: \.offset) { index, entry in
                    if index > 0 { Divider().background(Theme.divider) }
                    HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(shortDate(entry.date))
                                .font(Theme.Font.subheadline)
                                .foregroundColor(Theme.textPrimary)
                            if let record = entry.record {
                                Text("Steps: \(record.steps.map { String($0) } ?? "—")")
                                    .font(Theme.Font.caption)
                                    .foregroundColor(Theme.textSecondary)
                                Text("Walked: \(record.walkingMinutes.map { String(format: "%.1f min", $0) } ?? "—")")
                                    .font(Theme.Font.caption)
                                    .foregroundColor(Theme.textSecondary)
                            } else {
                                Text("No readable data")
                                    .font(Theme.Font.caption)
                                    .foregroundColor(Theme.textTertiary)
                            }
                        }
                        Spacer()
                        if let coverage = entry.record?.coverage {
                            Text(coverage.rawValue.capitalized)
                                .font(Theme.Font.caption)
                                .foregroundColor(Theme.textTertiary)
                        }
                    }
                    .padding(Theme.Spacing.space4)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                }
            }
            .daymarkListGroup()
        }
    }

    private func shortDate(_ value: String) -> String {
        guard let date = HealthHistoryDates.parseDay(value, timeZone: viewModel.reportingTimeZone) else {
            return value
        }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

#Preview("Daily Movement") {
    NavigationStack {
        DailyMovementHistoryView()
    }
    .preferredColorScheme(.light)
}
