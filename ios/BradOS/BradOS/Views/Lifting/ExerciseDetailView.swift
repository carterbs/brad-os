import SwiftUI
import BradOSCore

/// Exercise details with a separate, optional equipment setup section.
struct ExerciseDetailView: View {
    let exerciseId: String
    @ObservedObject var viewModel: ExercisesViewModel
    @Environment(\.apiClient) private var apiClient
    @Environment(\.equipmentSetupCache) private var equipmentSetupCache
    @State private var showingEquipmentEditor = false

    private var exercise: Exercise? {
        viewModel.exercises.first(where: { $0.id == exerciseId })
    }

    var body: some View {
        ScrollView {
            if let exercise {
                VStack(alignment: .leading, spacing: Theme.Spacing.space5) {
                    exerciseFieldsSection(exercise)
                    equipmentSection(exercise)
                    historySection(exercise)
                }
                .padding(Theme.Spacing.space4)
            } else {
                EmptyStateView(
                    iconName: "dumbbell",
                    title: "Exercise Unavailable",
                    message: "This exercise is no longer in the library."
                )
                .padding(Theme.Spacing.space6)
            }
        }
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle(exercise?.name ?? "Exercise")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showingEquipmentEditor) {
            if let exercise {
                EquipmentSetupEditorView(
                    exercise: exercise,
                    apiClient: apiClient,
                    cache: equipmentSetupCache
                ) { updatedExercise in
                    viewModel.applyUpdatedExercise(updatedExercise)
                }
            }
        }
    }

    @ViewBuilder
    private func exerciseFieldsSection(_ exercise: Exercise) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Exercise")

            HStack {
                Text("Name")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                Spacer()
                Text(exercise.name)
                    .font(Theme.Font.detail)
                    .foregroundColor(Theme.textPrimary)
                    .multilineTextAlignment(.trailing)
            }

            HStack {
                Text("Weight increment")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                Spacer()
                Text("+\(exercise.weightIncrement.formatted()) lbs")
                    .font(Theme.Font.detail)
                    .foregroundColor(Theme.textPrimary)
                    .monospacedDigit()
            }

            if exercise.isCustom {
                GenericBadge(text: "Custom", color: Theme.interactivePrimary, fill: Theme.infoFill)
            }
        }
        .stereoSection()
    }

    @ViewBuilder
    private func equipmentSection(_ exercise: Exercise) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Equipment Setup")

            if let setup = exercise.equipmentSetup, setup.hasVisibleContent {
                EquipmentSetupSummaryView(setup: setup)

                Button("Edit Equipment Setup") {
                    showingEquipmentEditor = true
                }
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityIdentifier("exercise-edit-equipment-setup")
            } else {
                Button {
                    showingEquipmentEditor = true
                } label: {
                    Label("Add equipment setup", systemImage: "plus.circle")
                        .font(Theme.Font.subheadline)
                        .fontWeight(.medium)
                        .foregroundColor(Theme.interactivePrimary)
                        .frame(minHeight: Theme.Dimensions.tapMin, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("exercise-add-equipment-setup")
            }

            Text("Setup is a reminder for this exercise. It does not affect weights, progression, or history.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func historySection(_ exercise: Exercise) -> some View {
        NavigationLink(value: ExerciseHistoryDestination(
            exerciseId: exercise.id,
            exerciseName: exercise.name
        )) {
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .foregroundColor(Theme.interactivePrimary)
                Text("View Exercise History")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(.caption2).weight(.semibold))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(minHeight: Theme.Dimensions.tapMin)
        }
        .buttonStyle(.plain)
        .stereoSection()
        .accessibilityIdentifier("exercise-view-history")
    }
}
