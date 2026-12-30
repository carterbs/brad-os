import SwiftUI
import BradOSCore

/// Calendar view showing activity history with filtering
struct HistoryView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var offlineCoordinator: OfflineWorkoutService
    @StateObject private var viewModel: CalendarViewModel
    @State private var selectedDate = Date()
    @State private var selectedFilter: ActivityType?
    @State private var showingDayDetail: Bool = false
    @State private var selectedDayActivities: [CalendarActivity] = []
    @State private var pendingWorkoutId: String?
    @State private var pendingStretchSessionId: String?

    init(apiClient: APIClientProtocol? = nil) {
        let client = apiClient ?? DefaultAPIClient.instance
        _viewModel = StateObject(wrappedValue: CalendarViewModel(apiClient: client))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Spacing.space6) {
                    // Filter Buttons
                    filterSection

                    // Calendar with loading/error states
                    if viewModel.isLoading {
                        LoadingView(message: "Loading calendar...")
                            .frame(minHeight: 300)
                    } else if let error = viewModel.error {
                        ErrorStateView(message: error) {
                            Task { await viewModel.fetchMonth() }
                        }
                        .frame(minHeight: 300)
                    } else {
                        MonthCalendarView(
                            viewModel: viewModel,
                            selectedDate: $selectedDate,
                            filter: selectedFilter,
                            onDayTapped: { _, activities in
                                selectedDayActivities = activities
                                showingDayDetail = !activities.isEmpty
                            }
                        )
                    }

                    // Legend
                    legendSection

                    // Pending local workouts saved on this device
                    localWorkoutsSection

                    // Health Trends
                    healthTrendsSection
                }
                .padding(Theme.Spacing.space4)
            }
            .background(AppBackground().ignoresSafeArea())
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.hidden, for: .navigationBar)
            .sheet(isPresented: $showingDayDetail) {
                DayDetailSheet(
                    date: selectedDate,
                    activities: selectedDayActivities,
                    onWorkoutTapped: { workoutId in
                        pendingWorkoutId = workoutId
                        showingDayDetail = false
                    },
                    onStretchTapped: { sessionId in
                        pendingStretchSessionId = sessionId
                        showingDayDetail = false
                    }
                )
                .presentationDetents([.medium, .large], selection: .constant(.large))
                .presentationDragIndicator(.visible)
            }
            .navigationDestination(isPresented: Binding(
                get: { pendingStretchSessionId != nil },
                set: { if !$0 { pendingStretchSessionId = nil } }
            )) {
                if let sessionId = pendingStretchSessionId {
                    StretchSessionDetailView(sessionId: sessionId)
                }
            }
            .onChange(of: showingDayDetail) { _, isShowing in
                // Navigate to workout after sheet dismisses
                if !isShowing, let workoutId = pendingWorkoutId {
                    pendingWorkoutId = nil
                    appState.navigateToWorkout(workoutId)
                }
            }
            .task {
                await viewModel.fetchMonth()
                await offlineCoordinator.refreshFromStore()
            }
        }
    }

    // MARK: - Pending Local Workouts

    @ViewBuilder
    private var localWorkoutsSection: some View {
        if !pendingLocalOverlays.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                SectionHeader(title: "On This iPhone")
                VStack(spacing: Theme.Spacing.space2) {
                    ForEach(pendingLocalOverlays, id: \.attemptId) { entry in
                        Button {
                            appState.navigateToWorkout(entry.workoutId)
                        } label: {
                            localWorkoutRow(entry)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("history.localWorkout.\(entry.workoutId)")
                    }
                }
            }
        }
    }

    private var pendingLocalOverlays: [OfflineWorkoutHistoryOverlayEntry] {
        offlineCoordinator.historyOverlay
    }

    private func localWorkoutRow(_ entry: OfflineWorkoutHistoryOverlayEntry) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            Image(systemName: "dumbbell.fill")
                .font(.system(.subheadline, weight: .medium))
                .foregroundStyle(Theme.lifting)
                .frame(width: Theme.Dimensions.iconFrameSM)
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text(offlineCoordinator.workoutForDisplay(workoutId: entry.workoutId)?.planDayName ?? "Workout")
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                Text(localWorkoutSubtitle(entry))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                Text(localWorkoutStatus(entry))
                    .font(Theme.Font.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(localWorkoutStatusColor(entry))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(Theme.Spacing.space3)
        .background(Theme.warningFill)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
        .contentShape(Rectangle())
    }

    private func localWorkoutSubtitle(_ entry: OfflineWorkoutHistoryOverlayEntry) -> String {
        guard let summary = entry.localSummary else { return "Saved on this iPhone" }
        return "\(summary.completedSetCount) completed · \(summary.skippedSetCount) skipped"
    }

    private func localWorkoutStatus(_ entry: OfflineWorkoutHistoryOverlayEntry) -> String {
        if entry.hasUnresolvedConflict {
            return "Needs review · Saved on this iPhone"
        }
        if entry.status == .completedLocally {
            return "Workout finished · Saved on this iPhone · Sync pending"
        }
        if entry.status == .active {
            return "Saved locally · Sync pending"
        }
        return entry.isConfirmedSynced ? "Synced" : "Saved locally"
    }

    private func localWorkoutStatusColor(_ entry: OfflineWorkoutHistoryOverlayEntry) -> Color {
        entry.isConfirmedSynced && !entry.hasUnresolvedConflict ? Theme.success : Theme.warning
    }

    // MARK: - Health Trends Section

    @ViewBuilder
    private var healthTrendsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Health Trends")

            VStack(spacing: 0) {
                NavigationLink(destination: HealthMetricHistoryView(.hrv)) {
                    SettingsRow(
                        title: "HRV History",
                        subtitle: "Heart rate variability trends",
                        iconName: "waveform.path.ecg",
                        iconColor: Theme.interactivePrimary,
                        accessory: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(Theme.textTertiary)
                        }
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                Divider().background(Theme.divider)

                NavigationLink(destination: HealthMetricHistoryView(.rhr)) {
                    SettingsRow(
                        title: "RHR History",
                        subtitle: "Resting heart rate trends",
                        iconName: "heart.fill",
                        iconColor: Theme.destructive,
                        accessory: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(Theme.textTertiary)
                        }
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                Divider().background(Theme.divider)

                NavigationLink(destination: SleepHistoryView()) {
                    SettingsRow(
                        title: "Sleep History",
                        subtitle: "Sleep duration and stage trends",
                        iconName: "bed.double.fill",
                        iconColor: Theme.interactiveSecondary,
                        accessory: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(Theme.textTertiary)
                        }
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            }
            .stereoListGroup()
        }
    }

    // MARK: - Filter Section

    @ViewBuilder
    private var filterSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.space2) {
                FilterChip(title: "All", isSelected: selectedFilter == nil) {
                    selectedFilter = nil
                }

                ForEach(ActivityType.allCases, id: \.self) { type in
                    FilterChip(
                        title: type.displayName,
                        isSelected: selectedFilter == type
                    ) {
                        selectedFilter = type
                    }
                }
            }
        }
    }

    // MARK: - Legend Section

    @ViewBuilder
    private var legendSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Text("Legend")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)

            HStack(spacing: Theme.Spacing.space6) {
                ForEach(ActivityType.allCases, id: \.self) { type in
                    HStack(spacing: Theme.Spacing.space1) {
                        Circle()
                            .fill(type.color)
                            .frame(width: Theme.Dimensions.dotMD, height: Theme.Dimensions.dotMD)
                        Text(type.displayName)
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
    }
}

#Preview("History View") {
    HistoryView(apiClient: MockAPIClient())
        .environmentObject(OfflineWorkoutPreviewSupport.makeCoordinator())
        .environmentObject(AppState())
        .preferredColorScheme(.light)
        .background(AppBackground().ignoresSafeArea())
}

#Preview("History View - Loading") {
    HistoryView(apiClient: MockAPIClient.withDelay(10.0))
        .environmentObject(OfflineWorkoutPreviewSupport.makeCoordinator())
        .environmentObject(AppState())
        .preferredColorScheme(.light)
        .background(AppBackground().ignoresSafeArea())
}

#Preview("History View - Error") {
    HistoryView(apiClient: MockAPIClient.failing())
        .environmentObject(OfflineWorkoutPreviewSupport.makeCoordinator())
        .environmentObject(AppState())
        .preferredColorScheme(.light)
        .background(AppBackground().ignoresSafeArea())
}
