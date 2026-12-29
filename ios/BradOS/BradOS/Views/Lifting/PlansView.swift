import SwiftUI
import BradOSCore

/// View displaying workout plans library
struct PlansView: View {
    @Binding var navigationPath: NavigationPath
    @Environment(\.apiClient) private var apiClient

    @State private var plans: [Plan] = []
    @State private var isLoading: Bool = true
    @State private var error: String?
    @State private var showingNewPlanSheet: Bool = false

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space4) {
                if isLoading {
                    LoadingView()
                        .frame(maxWidth: .infinity, minHeight: 200)
                } else if let error = error {
                    ErrorStateView(
                        message: error,
                        retryAction: { Task { await loadPlans() } }
                    )
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else if plans.isEmpty {
                    EmptyStateView(
                        iconName: "list.bullet.clipboard",
                        title: "No Plans Yet",
                        message: "Create your first workout plan to get started.",
                        buttonTitle: "Create Plan"
                    ) {
                        showingNewPlanSheet = true
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ForEach(plans) { plan in
                        PlanCard(plan: plan) {
                            navigationPath.append(PlanDestination(planId: plan.id))
                        }
                    }
                }
            }
            .padding(Theme.Spacing.space4)
        }
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle("Plans")
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(
                    action: { showingNewPlanSheet = true },
                    label: { Image(systemName: "plus") }
                )
            }
        }
        .sheet(isPresented: $showingNewPlanSheet) {
            CreatePlanSheet(onPlanCreated: { newPlan in
                plans.append(newPlan)
            })
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .task {
            await loadPlans()
        }
    }

    private func loadPlans() async {
        isLoading = true
        error = nil
        do {
            var fetchedPlans = try await apiClient.getPlans()
            // Enrich each plan with its days so the card can show day count
            for i in fetchedPlans.indices {
                do {
                    let days = try await apiClient.getPlanDays(planId: fetchedPlans[i].id)
                    fetchedPlans[i].days = days
                } catch {
                    DebugLogger.error("Failed to load days for plan \(fetchedPlans[i].id): \(error)", attributes: ["source": "PlansView"])
                }
            }
            plans = fetchedPlans
            isLoading = false
        } catch {
            self.error = "Failed to load plans: \(error.localizedDescription)"
            isLoading = false
        }
    }
}

/// Card displaying a workout plan
struct PlanCard: View {
    let plan: Plan
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                HStack {
                    Text(plan.name)
                        .font(Theme.Font.headline)
                        .foregroundColor(Theme.textPrimary)

                    Spacer()

                    Image(systemName: "chevron.right")
                        .foregroundColor(Theme.textSecondary)
                }

                HStack(spacing: Theme.Spacing.space6) {
                    Label("\(plan.durationWeeks) weeks", systemImage: "calendar")
                    Label("\(plan.days?.count ?? 0) days/week", systemImage: "repeat")
                }
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .monospacedDigit()

                if let days = plan.days, !days.isEmpty {
                    Divider()
                        .background(Theme.divider)

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(days.prefix(3)) { day in
                            HStack {
                                Text(day.dayOfWeekName)
                                    .font(Theme.Font.caption)
                                    .foregroundColor(Theme.textSecondary)
                                    .frame(width: 80, alignment: .leading)

                                Text(day.name)
                                    .font(Theme.Font.caption)
                                    .foregroundColor(Theme.textPrimary)
                            }
                        }

                        if days.count > 3 {
                            Text("+\(days.count - 3) more days")
                                .font(Theme.Font.caption)
                                .foregroundColor(Theme.interactivePrimary)
                        }
                    }
                }
            }
            .daymarkSection(padding: Theme.Spacing.space4)
        }
        .buttonStyle(PlainButtonStyle())
    }
}

/// Detail view for a single plan
struct PlanDetailView: View {
    let planId: String
    @Environment(\.apiClient) private var apiClient
    @Environment(\.dismiss) private var dismiss

    @State private var plan: Plan?
    @State private var isLoading: Bool = true
    @State private var error: String?
    @State private var showingDeleteAlert: Bool = false
    @State private var showingEditComingSoon: Bool = false
    @State private var isDeleting: Bool = false
    @State private var hasActiveMesocycle: Bool = false
    @State private var editingDay: PlanDay?

    var body: some View {
        ScrollView {
            if isLoading {
                LoadingView()
                    .frame(maxWidth: .infinity, minHeight: 300)
            } else if let error = error {
                ErrorStateView(
                    message: error,
                    retryAction: { Task { await loadPlan() } }
                )
                .frame(maxWidth: .infinity, minHeight: 300)
            } else if let plan = plan {
                VStack(spacing: Theme.Spacing.space6) {
                    // Plan Info
                    planInfoSection(plan)

                    // Days
                    if let days = plan.days {
                        daysSection(days)
                    }

                    // Actions
                    actionsSection
                }
                .padding(Theme.Spacing.space4)
            }
        }
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle(plan?.name ?? "Plan")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu(
                    content: {
                        Button(
                            action: { showingEditComingSoon = true },
                            label: { Label("Edit Plan", systemImage: "pencil") }
                        )
                        Button(
                            role: .destructive,
                            action: { showingDeleteAlert = true },
                            label: { Label("Delete Plan", systemImage: "trash") }
                        )
                    },
                    label: {
                        Image(systemName: "ellipsis.circle")
                    }
                )
                .disabled(isDeleting)
            }
        }
        .alert("Delete Plan?" as LocalizedStringKey, isPresented: $showingDeleteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task { await deletePlan() }
            }
        } message: {
            Text("This will permanently delete this plan. Any mesocycles using this plan will not be affected.")
        }
        .alert("Coming Soon" as LocalizedStringKey, isPresented: $showingEditComingSoon) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Plan editing is not yet available. This feature is coming in a future update.")
        }
        .sheet(item: $editingDay) { day in
            PlanDayExerciseOrderEditor(planId: planId, day: day) {
                Task { await loadPlan() }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .task {
            await loadPlan()
        }
    }

    private func loadPlan() async {
        isLoading = true
        error = nil
        do {
            var fetchedPlan = try await apiClient.getPlan(id: planId)
            // Fetch days with exercises populated
            let days = try await apiClient.getPlanDays(planId: planId)
            fetchedPlan.days = days
            plan = fetchedPlan
            // Check for active mesocycle using this plan
            let activeMeso = try? await apiClient.getActiveMesocycle()
            hasActiveMesocycle = activeMeso?.planId == planId
            isLoading = false
        } catch {
            self.error = "Failed to load plan: \(error.localizedDescription)"
            isLoading = false
        }
    }

    private func deletePlan() async {
        isDeleting = true
        do {
            try await apiClient.deletePlan(id: planId)
            dismiss()
        } catch {
            self.error = "Failed to delete plan: \(error.localizedDescription)"
            isDeleting = false
        }
    }

    @ViewBuilder
    private func planInfoSection(_ plan: Plan) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Text("Plan Details")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)

            HStack(spacing: Theme.Spacing.space6) {
                statColumn(value: "\(plan.durationWeeks)", label: "weeks")
                Divider().frame(height: 40)
                statColumn(value: "\(plan.days?.count ?? 0)", label: "days/week")
                Divider().frame(height: 40)
                statColumn(value: "\(totalExercises)", label: "exercises")
            }
            .frame(maxWidth: .infinity)
            .daymarkListGroup()
        }
    }

    @ViewBuilder
    private func statColumn(value: String, label: String) -> some View {
        VStack {
            Text(value)
                .font(Theme.Font.title)
                .fontWeight(.bold)
                .foregroundColor(Theme.interactivePrimary)
                .monospacedDigit()
            Text(label)
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
        }
    }

    private var totalExercises: Int {
        plan?.days?.reduce(0) { $0 + ($1.exercises?.count ?? 0) } ?? 0
    }

    @ViewBuilder
    private func daysSection(_ days: [PlanDay]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Workout Days")

            ForEach(days) { day in
                PlanDayCard(day: day) {
                    editingDay = day
                }
            }
        }
    }

    @ViewBuilder
    private var actionsSection: some View {
        VStack(spacing: Theme.Spacing.space4) {
            if hasActiveMesocycle {
                HStack {
                    Image(systemName: "info.circle")
                    Text("A mesocycle is already active for this plan.")
                }
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .frame(maxWidth: .infinity)
                .daymarkSection(padding: Theme.Spacing.space4)
            } else {
                Button(
                    action: { /* Start mesocycle with this plan */ },
                    label: {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("Start Mesocycle")
                        }
                        .frame(maxWidth: .infinity)
                    }
                )
                .buttonStyle(PrimaryButtonStyle())
            }
        }
    }
}

#Preview {
    NavigationStack {
        PlansView(navigationPath: .constant(NavigationPath()))
    }
    .environment(\.apiClient, MockAPIClient())
    .preferredColorScheme(.light)
    .background(AppBackground().ignoresSafeArea())
}
