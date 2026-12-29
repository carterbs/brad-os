import SwiftUI
import BradOSCore

/// Card displaying a single week's workouts
struct WeekCard: View {
    let week: WeekSummary
    let isActiveWeek: Bool
    let hasInProgressWorkout: Bool
    @Binding var navigationPath: NavigationPath

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            weekHeader
            ForEach(week.workouts) { workout in
                workoutRow(workout)
            }
        }
        .padding(Theme.Spacing.space4)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(isActiveWeek ? Theme.lifting : Theme.divider)
                .frame(height: isActiveWeek ? 2 : 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private var weekHeader: some View {
        HStack {
            Text(week.isDeload ? "Deload Week" : "Week \(week.weekNumber)")
                .font(Theme.Font.subheadline)
                .fontWeight(.semibold)
                .foregroundColor(
                    isActiveWeek ? Theme.interactivePrimary : Theme.textPrimary
                )
                .monospacedDigit()

            if week.isComplete {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(.caption))
                    .foregroundColor(Theme.success)
            }

            Spacer()

            if isActiveWeek {
                Text("Active")
                    .font(Theme.Font.badge)
                    .fontWeight(.semibold)
                    .foregroundColor(Theme.textOnAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.interactivePrimary)
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: Theme.CornerRadius.sm,
                            style: .continuous
                        )
                    )
            }
        }
    }

    private func workoutStatusBadge(for status: WorkoutStatus) -> some View {
        Text(statusText(for: status))
            .font(Theme.Font.caption)
            .fontWeight(.medium)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(statusColor(for: status).opacity(0.2))
            .foregroundColor(statusColor(for: status))
            .clipShape(
                RoundedRectangle(
                    cornerRadius: Theme.CornerRadius.sm,
                    style: .continuous
                )
            )
    }

    @ViewBuilder
    private func workoutRow(_ workout: WorkoutSummary) -> some View {
        let canStart = canStartWorkout(workout)
        let isTappable = workout.status == .inProgress
            || workout.status == .completed
            || (workout.status == .pending && canStart)

        HStack {
            Circle()
                .fill(statusColor(for: workout.status))
                .frame(width: 8, height: 8)

            Text(workout.dayName)
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textPrimary)

            Spacer()

            workoutStatusBadge(for: workout.status)

            if isTappable {
                Image(systemName: "chevron.right")
                    .font(.system(.caption))
                    .foregroundColor(Theme.textSecondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .opacity(workout.status == .pending && !canStart ? 0.5 : 1.0)
        .onTapGesture {
            if isTappable {
                navigationPath.append(
                    WorkoutDestination(workoutId: workout.id)
                )
            }
        }
    }

    private func canStartWorkout(_ workout: WorkoutSummary) -> Bool {
        guard workout.status == .pending else { return true }
        return !hasInProgressWorkout
    }

    private func statusColor(for status: WorkoutStatus) -> Color {
        switch status {
        case .completed: return Theme.success
        case .skipped: return Theme.neutral
        case .inProgress: return Theme.warning
        case .pending: return Theme.Background.surface
        }
    }

    private func statusText(for status: WorkoutStatus) -> String {
        switch status {
        case .completed: return "Completed"
        case .skipped: return "Skipped"
        case .inProgress: return "In Progress"
        case .pending: return "Scheduled"
        }
    }
}

/// Card displaying a completed mesocycle
struct CompletedMesocycleCard: View {
    let mesocycle: Mesocycle

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(mesocycle.planName ?? "Mesocycle")
                    .font(Theme.Font.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textPrimary)

                Text(dateRange)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                GenericBadge(
                    text: mesocycle.status == .completed
                        ? "Completed" : "Cancelled",
                    color: mesocycle.status == .completed
                        ? Theme.success : Theme.neutral,
                    fill: mesocycle.status == .completed
                        ? Theme.successFill : Theme.neutralFill
                )

                Text(
                    "\(mesocycle.completedWorkouts ?? 0)"
                    + "/\(mesocycle.totalWorkouts ?? 0) workouts"
                )
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .monospacedDigit()
            }
        }
        .daymarkSection(padding: Theme.Spacing.space4)
    }

    private var dateRange: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        let start = formatter.string(from: mesocycle.startDate)

        if let endDate = Calendar.current.date(
            byAdding: .weekOfYear, value: mesocycle.durationWeeks ?? 7, to: mesocycle.startDate
        ) {
            let end = formatter.string(from: endDate)
            return "\(start) - \(end)"
        }
        return start
    }
}

/// Sheet for creating a new mesocycle
struct NewMesocycleSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPlan = Plan.mockPlans.first
    @State private var startDate = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section("Plan") {
                    Picker("Select Plan", selection: $selectedPlan) {
                        ForEach(Plan.mockPlans) { plan in
                            Text(plan.name).tag(plan as Plan?)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("Start Date") {
                    DatePicker(
                        "Start Date",
                        selection: $startDate,
                        displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                }
            }
            .stereoFormChrome()
            .navigationTitle("New Mesocycle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Start") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(selectedPlan == nil)
                }
            }
        }
    }
}
