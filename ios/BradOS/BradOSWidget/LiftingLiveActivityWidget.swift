import ActivityKit
import SwiftUI
import WidgetKit
import BradOSCore

private struct LiveActivityColors {
    let primary: Color
    let secondary: Color
    let accent: Color

    static let lockScreen = Self(
        primary: ThemeColors.textPrimary,
        secondary: ThemeColors.textSecondary,
        accent: ThemeColors.lifting
    )
    static let island = Self(
        primary: ThemeColors.bgSurface,
        secondary: ThemeColors.bgDeep,
        accent: ThemeColors.success
    )
}

struct LiftingLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LiftingWorkoutActivityAttributes.self) { context in
            LiftingLiveActivityLockScreen(context: context)
                .activityBackgroundTint(ThemeColors.bgSurface)
                .activitySystemActionForegroundColor(ThemeColors.textPrimary)
                .widgetURL(LiftingWorkoutActivityRoute.url(workoutId: context.attributes.workoutId))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "dumbbell.fill")
                        .foregroundStyle(LiveActivityColors.island.accent)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    elapsedTime(context.attributes.startedAt, colors: .island)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    presentationTimeline(for: context) { date in
                        VStack(alignment: .leading, spacing: 5) {
                            if LiftingLiveActivityStateReducer.displayedStatus(
                                for: context.state,
                                at: date,
                                isStale: context.isStale
                            ) != nil {
                                exerciseAndTarget(context.state, colors: .island)
                            }
                            restCountdown(context, at: date, colors: .island)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } compactLeading: {
                compactSetStatus(context)
            } compactTrailing: {
                compactRestStatus(context)
            } minimal: {
                minimalRestStatus(context)
            }
            .keylineTint(LiveActivityColors.island.accent)
            .widgetURL(LiftingWorkoutActivityRoute.url(workoutId: context.attributes.workoutId))
        }
    }
}

private struct LiftingLiveActivityLockScreen: View {
    let context: ActivityViewContext<LiftingWorkoutActivityAttributes>

    var body: some View {
        presentationTimeline(for: context) { date in
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "dumbbell.fill")
                        .foregroundStyle(ThemeColors.lifting)
                    Text("LIFTING")
                        .font(.caption.weight(.bold))
                        .tracking(1)
                        .foregroundStyle(ThemeColors.textSecondary)
                    Spacer(minLength: 8)
                    elapsedTime(context.attributes.startedAt, colors: .lockScreen)
                }

                if context.state.freshness == .unavailable {
                    Text("Workout status unavailable")
                        .font(.headline)
                        .foregroundStyle(ThemeColors.textPrimary)
                } else if LiftingLiveActivityStateReducer.displayedStatus(
                    for: context.state,
                    at: date,
                    isStale: context.isStale
                ) == nil {
                    Text("Workout status needs refresh")
                        .font(.headline)
                        .foregroundStyle(ThemeColors.textPrimary)
                } else {
                    exerciseAndTarget(context.state, colors: .lockScreen)
                    restCountdown(context, at: date, colors: .lockScreen)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private func exerciseAndTarget(_ state: LiftingLiveActivityContent, colors: LiveActivityColors) -> some View {
    VStack(alignment: .leading, spacing: 3) {
        Text(state.exerciseName ?? (state.showsPrivateDetails ? "Workout" : "Current set"))
            .font(.headline.weight(.semibold))
            .foregroundStyle(colors.primary)
            .lineLimit(1)
        HStack(spacing: 8) {
            if state.hasNextSet,
               let setNumber = state.setNumber,
               let totalSets = state.totalSets {
                Text("Set \(setNumber) of \(totalSets)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(colors.secondary)
            } else {
                Text("All sets complete")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(colors.secondary)
            }
            if state.showsPrivateDetails,
               let reps = state.targetReps,
               let weight = state.targetWeight {
                Text("\(LiftingWeightFormatter.format(weight)) lb × \(reps)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(colors.primary)
            }
        }
    }
}

private func restCountdown(
    _ context: ActivityViewContext<LiftingWorkoutActivityAttributes>,
    at date: Date,
    colors: LiveActivityColors
) -> some View {
    let status = LiftingLiveActivityStateReducer.displayedStatus(
        for: context.state,
        at: date,
        isStale: context.isStale
    )
    return HStack(spacing: 6) {
        Image(systemName: "timer")
            .foregroundStyle(colors.accent)
        Text(restLabel(context, at: date))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(colors.primary)
        Spacer(minLength: 0)
        if status == .resting, let deadline = context.state.restDeadline {
            Text(timerInterval: date...deadline, countsDown: true)
                .font(.title3.monospacedDigit().weight(.bold))
                .foregroundStyle(colors.accent)
        }
    }
}

private func compactSetStatus(
    _ context: ActivityViewContext<LiftingWorkoutActivityAttributes>
) -> some View {
    presentationTimeline(for: context) { date in
        let state = context.state
        Group {
            if LiftingLiveActivityStateReducer.displayedStatus(
                for: state,
                at: date,
                isStale: context.isStale
            ) != nil,
               state.hasNextSet,
               let setNumber = state.setNumber,
               let totalSets = state.totalSets {
                Text("\(setNumber)/\(totalSets)")
                    .font(.caption2.weight(.bold))
                    .monospacedDigit()
            } else {
                Image(systemName: "dumbbell.fill")
            }
        }
        .foregroundStyle(LiveActivityColors.island.primary)
    }
}

private func compactRestStatus(
    _ context: ActivityViewContext<LiftingWorkoutActivityAttributes>
) -> some View {
    presentationTimeline(for: context) { date in
        let status = LiftingLiveActivityStateReducer.displayedStatus(
            for: context.state,
            at: date,
            isStale: context.isStale
        )
        Group {
            if status == .resting, let deadline = context.state.restDeadline {
                Text(timerInterval: date...deadline, countsDown: true)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 43, alignment: .trailing)
            } else {
                Text(status == .ready ? "RDY" : "—")
                    .font(.caption2.weight(.bold))
            }
        }
        .foregroundStyle(LiveActivityColors.island.accent)
        .accessibilityLabel(minimalStatusLabel(status, freshness: context.state.freshness))
    }
}

private func minimalRestStatus(
    _ context: ActivityViewContext<LiftingWorkoutActivityAttributes>
) -> some View {
    presentationTimeline(for: context) { date in
        let status = LiftingLiveActivityStateReducer.displayedStatus(
            for: context.state,
            at: date,
            isStale: context.isStale
        )
        Group {
            if status == .resting, let deadline = context.state.restDeadline {
                Text(timerInterval: date...deadline, countsDown: true)
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .multilineTextAlignment(.center)
                    .frame(width: 38)
            } else if status == .ready || status == .allSetsComplete {
                Image(systemName: "checkmark")
            } else {
                Image(systemName: context.state.freshness == .unavailable ? "questionmark" : "exclamationmark")
            }
        }
        .accessibilityLabel(minimalStatusLabel(status, freshness: context.state.freshness))
        .foregroundStyle(LiveActivityColors.island.accent)
    }
}

private func minimalStatusLabel(
    _ status: LiftingLiveActivityStatus?,
    freshness: LiftingLiveActivityFreshness
) -> String {
    guard let status else {
        return freshness == .unavailable ? "Workout status unavailable" : "Workout status stale"
    }
    switch status {
    case .resting: return "Rest countdown"
    case .ready: return "Ready"
    case .allSetsComplete: return "All sets complete"
    }
}

private func elapsedTime(_ startedAt: Date, colors: LiveActivityColors) -> some View {
    Text(startedAt, style: .timer)
        .font(.caption.monospacedDigit().weight(.medium))
        .foregroundStyle(colors.secondary)
        .multilineTextAlignment(.trailing)
        .frame(width: 66, alignment: .trailing)
}

private func restLabel(
    _ context: ActivityViewContext<LiftingWorkoutActivityAttributes>,
    at date: Date
) -> String {
    guard let status = LiftingLiveActivityStateReducer.displayedStatus(
        for: context.state,
        at: date,
        isStale: context.isStale
    ) else {
        return context.state.freshness == .unavailable ? "Unavailable" : "Stale"
    }
    switch status {
    case .resting: return "Rest"
    case .ready: return "Ready"
    case .allSetsComplete: return "All sets complete"
    }
}

@ViewBuilder
private func presentationTimeline<Content: View>(
    for context: ActivityViewContext<LiftingWorkoutActivityAttributes>,
    @ViewBuilder content: @escaping (Date) -> Content
) -> some View {
    if context.state.restDeadline == nil {
        TimelineView(.explicit(presentationDates(for: context))) { timeline in
            content(timeline.date)
        }
    } else {
        // Recompute deadline-derived state locally while a verified rest is active,
        // including after the app backgrounds and the countdown reaches zero.
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            content(timeline.date)
        }
    }
}

private func presentationDates(
    for context: ActivityViewContext<LiftingWorkoutActivityAttributes>
) -> [Date] {
    var dates: [Date] = [.now]
    if let staleDate = LiftingLiveActivityStateReducer.staleDate(for: context.state) {
        dates.append(staleDate)
    }
    return Array(Set(dates)).sorted()
}
