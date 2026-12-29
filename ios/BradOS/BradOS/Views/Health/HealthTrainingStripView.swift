import SwiftUI
import BradOSCore

extension HealthTrainingKind {
    var symbolName: String {
        switch self {
        case .lift: return "dumbbell.fill"
        case .ride: return "bicycle"
        case .stretch: return "figure.flexibility"
        case .meditation: return "leaf.fill"
        }
    }

    var tint: Color {
        switch self {
        case .lift: return Theme.lifting
        case .ride: return Theme.cycling
        case .stretch: return Theme.stretch
        case .meditation: return Theme.meditation
        }
    }
}

extension HealthActivityKind {
    var otherActivitySymbolName: String {
        switch self {
        case .walking: return "figure.walk"
        case .hiking: return "figure.hiking"
        case .running: return "figure.run"
        case .swimming: return "figure.pool.swim"
        case .yoga: return "figure.yoga"
        case .lifting: return "dumbbell.fill"
        case .cycling: return "bicycle"
        case .stretching: return "figure.flexibility"
        case .meditation: return "leaf.fill"
        case .other: return "figure.mixed.cardio"
        }
    }
}

struct HealthTrainingStripView: View {
    let days: [HealthTrainingStripDayPresentation]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if days.isEmpty {
            Text("No training days available in this range")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .padding(Theme.Spacing.space4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                .stereoListGroup()
        } else if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 0) {
                ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                    if index > 0 {
                        Divider().background(Theme.divider)
                    }
                    HealthTrainingStripDayRow(day: day)
                }
            }
            .stereoListGroup()
        } else {
            LazyVGrid(columns: columns, spacing: 0) {
                ForEach(days) { day in
                    HealthTrainingStripDayCell(day: day)
                }
            }
            .padding(.vertical, Theme.Spacing.space2)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                    .stroke(Theme.divider, lineWidth: 1)
            )
            .accessibilityIdentifier("health.training.strip")
        }
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: 0), count: 7)
    }
}

struct HealthTrainingLegend: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.space3) { legendItems }
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) { legendItems }
        }
        .font(Theme.Font.caption)
        .foregroundColor(Theme.textSecondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Activity icons: Lift, Ride, Stretch, Meditation")
    }

    private var legendItems: some View {
        ForEach(HealthTrainingKind.allCases, id: \.self) { kind in
            HStack(spacing: Theme.Spacing.space1) {
                Image(systemName: kind.symbolName)
                    .foregroundColor(kind.tint)
                    .accessibilityHidden(true)
                Text(kind.title)
            }
            .fixedSize()
        }
    }
}

private struct HealthTrainingStripDayCell: View {
    let day: HealthTrainingStripDayPresentation

    var body: some View {
        VStack(spacing: 3) {
            Text(day.weekdayLabel)
                .font(Theme.Font.badge)
                .foregroundColor(Theme.textSecondary)
            Text(day.dayNumber)
                .font(Theme.Font.detail)
                .fontWeight(day.isToday ? .bold : .medium)
                .underline(day.isToday)
                .foregroundColor(Theme.textPrimary)
            dayMarkers
        }
        .frame(maxWidth: .infinity, minHeight: 94, alignment: .top)
        .padding(.horizontal, 2)
        .padding(.vertical, Theme.Spacing.space1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(day.accessibilityLabel)
        .accessibilityIdentifier("health.training.day.\(day.dayKey)")
    }

    @ViewBuilder
    private var dayMarkers: some View {
        if day.isRestDay {
            Text("Rest")
                .font(Theme.Font.badge)
                .foregroundColor(Theme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(height: 36, alignment: .center)
        } else {
            if day.hasScheduledPlan {
                HStack(spacing: 1) {
                    statusMarker(kind: .lift, status: day.liftStatus)
                    statusMarker(kind: .ride, status: day.rideStatus)
                }
            } else {
                Text("No plan")
                    .font(Theme.Font.badge)
                    .foregroundColor(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            HStack(spacing: 1) {
                completedMarker(kind: .stretch, isCompleted: day.stretchCompleted)
                completedMarker(kind: .meditation, isCompleted: day.meditationCompleted)
                otherActivityMarker
            }
            .frame(height: 16)
        }
    }

    @ViewBuilder
    private func statusMarker(
        kind: HealthTrainingKind,
        status: HealthTrainingEntryStatus?
    ) -> some View {
        Group {
            switch status {
            case .completed:
                Image(systemName: kind.symbolName)
                    .foregroundColor(kind.tint)
            case .fulfilled:
                Image(systemName: "arrow.right")
                    .foregroundColor(Theme.interactivePrimary)
            case .missed:
                Image(systemName: "xmark")
                    .foregroundColor(Theme.destructive)
            case .pending:
                Image(systemName: "clock")
                    .foregroundColor(Theme.interactivePrimary)
            case .paused:
                Image(systemName: "pause.fill")
                    .foregroundColor(Theme.textSecondary)
            case .planned:
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Theme.textSecondary, style: StrokeStyle(lineWidth: 1, dash: [2]))
                    Image(systemName: kind.symbolName)
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(Theme.textSecondary)
                }
            case nil:
                Color.clear
            }
        }
        .font(.system(size: 10, weight: .semibold))
        .frame(width: 11, height: 14)
    }

    @ViewBuilder
    private func completedMarker(
        kind: HealthTrainingKind,
        isCompleted: Bool
    ) -> some View {
        if isCompleted {
            Image(systemName: kind.symbolName)
                .foregroundColor(kind.tint)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 11, height: 14)
        } else {
            Color.clear.frame(width: 11, height: 14)
        }
    }

    @ViewBuilder
    private var otherActivityMarker: some View {
        if let first = day.otherActivityKinds.first {
            Image(systemName: first.otherActivitySymbolName)
                .foregroundColor(Theme.textSecondary)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 11, height: 14)
        }
    }
}

private struct HealthTrainingStripDayRow: View {
    let day: HealthTrainingStripDayPresentation

    private var summaryText: String {
        var parts: [String] = []
        if let liftStatus = day.liftStatus {
            parts.append("Lift \(HealthTrainingPresentation.statusTitle(liftStatus).lowercased())")
        }
        if let rideStatus = day.rideStatus {
            parts.append("Ride \(HealthTrainingPresentation.statusTitle(rideStatus).lowercased())")
        }
        if day.stretchCompleted { parts.append("Stretching completed") }
        if day.meditationCompleted { parts.append("Meditation completed") }
        parts.append(contentsOf: day.otherActivityKinds.map { "\($0.title) recorded" })
        if parts.isEmpty {
            return "Rest day, no plan"
        }
        let prefix = day.hasScheduledPlan ? "" : "No planned lift or ride · "
        return prefix + parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(day.weekdayLabel) \(day.dayNumber)")
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
                if day.isToday {
                    Text("Today")
                        .font(Theme.Font.badge)
                        .foregroundColor(Theme.interactivePrimary)
                }
            }
            .frame(minWidth: 64, alignment: .leading)
            Text(summaryText)
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.listRowMinHeight, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(day.accessibilityLabel)
    }
}

struct HealthTrainingActivityRow: View {
    let activity: HealthRecentActivity
    let timeZone: TimeZone

    private var dateText: String {
        HealthHistoryDates.dateFormatter("MMM d, yyyy", timeZone: timeZone).string(from: activity.date)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            VStack(alignment: .leading, spacing: 3) {
                Text(activity.title)
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
                if activity.isMatched || activity.isAmbiguous {
                    HStack(spacing: Theme.Spacing.space1) {
                        if activity.isMatched {
                            HealthTag(title: "Matched", tone: .info)
                        }
                        if activity.isAmbiguous {
                            HealthTag(title: "Possible duplicate", tone: .warning)
                        }
                    }
                }
                Text("\(activity.kind.title) · \(dateText) · \(activity.sourceLabel)")
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.space2)
            VStack(alignment: .trailing, spacing: Theme.Spacing.space1) {
                if let duration = HealthTrainingPresentation.activityDurationLabel(activity) {
                    Text(duration)
                        .font(Theme.Font.headline)
                        .monospacedDigit()
                        .foregroundColor(Theme.textPrimary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.listRowMinHeight, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            HealthTrainingPresentation.recentActivityAccessibilityLabel(activity, timeZone: timeZone)
        )
        .accessibilityHint("Opens activity history")
    }
}
