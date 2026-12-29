import SwiftUI
import BradOSCore

/// Card displaying a single week's workouts
struct WeekCard: View {
    let week: WeekSummary
    let isActiveWeek: Bool
    let hasInProgressWorkout: Bool
    let vacationSnapshot: VacationSnapshot?
    let planningTimeZone: TimeZone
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
                .font(Theme.Font.headline)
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
            .font(Theme.Font.badge)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(statusFill(for: status))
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
        let isPaused = isVacationPaused(workout)
        let isTappable = workout.status == .inProgress
            || workout.status == .completed
            || (workout.status == .pending && (canStart || isPaused))

        HStack {
            Circle()
                .fill(statusColor(for: workout.status))
                .frame(width: 8, height: 8)

            Text(workout.dayName)
                .font(Theme.Font.subheadline)
                .foregroundColor(
                    workout.status == .pending && !canStart && !isPaused
                        ? Theme.textSecondary
                        : Theme.textPrimary
                )

            Spacer()

            if isPaused {
                VacationStatusBadge(text: "Paused", systemImage: "pause.circle", tone: .neutral)
            } else {
                workoutStatusBadge(for: workout.status)
            }

            if isTappable {
                Image(systemName: "chevron.right")
                    .font(.system(.caption))
                    .foregroundColor(Theme.textSecondary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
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

    private func isVacationPaused(_ workout: WorkoutSummary) -> Bool {
        guard let vacationSnapshot, vacationSnapshot.isValid, workout.status == .pending else {
            return false
        }
        let date = VacationDates.planningDate(for: workout.scheduledDate, in: planningTimeZone)
        return vacationSnapshot.isPaused(on: date, scope: .training)
    }

    private func statusColor(for status: WorkoutStatus) -> Color {
        switch status {
        case .completed: return Theme.success
        case .skipped: return Theme.neutral
        case .inProgress: return Theme.warning
        case .pending: return Theme.info
        }
    }

    private func statusFill(for status: WorkoutStatus) -> Color {
        switch status {
        case .completed: return Theme.successFill
        case .skipped: return Theme.neutralFill
        case .inProgress: return Theme.warningFill
        case .pending: return Theme.infoFill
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
        .stereoSection(padding: Theme.Spacing.space4)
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
                    .disabled(selectedPlan == nil)
                }
            }
        }
    }
}
