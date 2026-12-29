import SwiftUI
import BradOSCore

/// Main meal plan view managing generation, critique, and finalization
struct MealPlanView: View {
    @State private var showNewPlanConfirmation = false
    @EnvironmentObject var appState: AppState
    @StateObject private var viewModel: MealPlanViewModel
    @State private var hasFinishedInitialLoad = false
    @State private var widgetDaySelection: MealPlanDaySelection?
    @State private var isViewingSavedPlan = false

    init(apiClient: APIClientProtocol? = nil) {
        if let apiClient = apiClient {
            let recipeCache = RecipeCacheService(apiClient: apiClient)
            _viewModel = StateObject(wrappedValue: MealPlanViewModel(apiClient: apiClient, recipeCache: recipeCache))
        } else {
            _viewModel = StateObject(wrappedValue: ViewModelFactory.makeMealPlanViewModel())
        }
    }

    var body: some View {
        NavigationStack {
            lifecycleModifiers(mealPlanContent)
        }
    }

    private var mealPlanContent: some View {
        VStack(spacing: 0) {
            stereoHeader

            ZStack {
                AppBackground()

                if viewModel.isLoading {
                    loadingState
                } else if let session = viewModel.session {
                    sessionContent(session)
                } else if viewModel.isMealPlanningPausedForCurrentWeek {
                    pausedWeekState(session: nil)
                } else {
                    emptyState
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func lifecycleModifiers<Content: View>(_ content: Content) -> some View {
        content
            .task { await loadMealPlan() }
            .onChange(of: appState.mealPlanWidgetRouteDelivery) { _, delivery in
                guard hasFinishedInitialLoad, let delivery else { return }
                applyMealPlanWidgetRoute(delivery)
            }
            .onChange(of: appState.vacationViewModel.snapshot?.revision) { _, _ in
                reloadForVacationChange()
            }
            .onChange(of: appState.vacationViewModel.planningDate) { _, _ in
                reloadForVacationChange()
            }
            .onChange(of: appState.mealPlanShowsSavedPlan) { _, showSavedPlan in
                guard showSavedPlan else { return }
                isViewingSavedPlan = true
                appState.mealPlanShowsSavedPlan = false
            }
            .onChange(of: viewModel.error) { _, error in
                guard error != nil else { return }
                recordMealPlanFailure()
            }
            .onReceive(NotificationCenter.default.publisher(for: MealPlanCacheService.scopeDidChangeNotification)) { _ in
                viewModel.resetForScopeChange()
                widgetDaySelection = nil
                isViewingSavedPlan = false
            }
            .onReceive(NotificationCenter.default.publisher(for: VacationCacheService.scopeDidChangeNotification)) { _ in
                viewModel.updateVacationSnapshot(nil)
                isViewingSavedPlan = false
            }
    }

    private func loadMealPlan() async {
        await appState.vacationViewModel.load()
        viewModel.updateVacationSnapshot(appState.vacationViewModel.snapshot)
        if appState.mealPlanShowsSavedPlan {
            isViewingSavedPlan = true
            appState.mealPlanShowsSavedPlan = false
        }
        await viewModel.loadExistingSession()
        #if DEBUG
        if ProcessInfo.processInfo.environment["BRAD_OS_FORCE_MEAL_PLAN_REFRESH"] == "1" {
            await viewModel.forceRefresh()
        }
        #endif
        hasFinishedInitialLoad = true
        if let delivery = appState.mealPlanWidgetRouteDelivery {
            applyMealPlanWidgetRoute(delivery)
        }
    }

    private func reloadForVacationChange() {
        guard hasFinishedInitialLoad else { return }
        viewModel.updateVacationSnapshot(appState.vacationViewModel.snapshot)
        isViewingSavedPlan = false
        Task { await viewModel.loadExistingSession() }
    }

    private func recordMealPlanFailure() {
        let attributes = TelemetryAttributes(
            outcome: .error,
            errorType: .mealplan,
            target: .api,
            source: .mealplan
        )
        Telemetry.recordEvent(.iosMealplanFailed, attributes: attributes)
        Telemetry.count(.bradIosMealplans, attributes: attributes)
    }

    // MARK: - Empty State (No Session)

    private var stereoHeader: some View {
        HStack(spacing: Theme.Spacing.space3) {
            if appState.isShowingMealPlan {
                Button {
                    appState.isShowingMealPlan = false
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .foregroundColor(Theme.interactivePrimary)
                .accessibilityLabel("Back")
            }

            Text("Meal Plan")
                .font(Theme.Font.screenTitle)
                .foregroundColor(Theme.textPrimary)

            Spacer()

            Button {
                Task { await viewModel.forceRefresh() }
            } label: {
                Group {
                    if viewModel.isRefreshing {
                        ProgressView()
                            .tint(Theme.interactivePrimary)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 17, weight: .semibold))
                    }
                }
                .frame(width: 44, height: 44)
            }
            .foregroundColor(Theme.interactivePrimary)
            .disabled(viewModel.isLoading || viewModel.isRefreshing)
            .accessibilityLabel("Refresh meal plan")
        }
        .padding(.horizontal, Theme.Spacing.space5)
        .padding(.vertical, Theme.Spacing.space4)
        .background(Theme.Background.base)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Spacer()
            emptyStateHeader

            if viewModel.hasNoSavedData {
                Text(viewModel.isOfflineWithoutSavedData
                    ? "No saved meal plan is available on this device. Connect to check the current plan."
                    : "No saved meal plan is available on this device. Connect to check the current plan or generate one.")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .accessibilityIdentifier("meal-plan-no-saved-data")
            }

            if !viewModel.isOfflineWithoutSavedData {
                Button(action: {
                    Task { await viewModel.generatePlan() }
                }, label: {
                    HStack {
                        Image(systemName: "sparkles")
                        Text("Generate Plan")
                    }
                    .frame(maxWidth: .infinity)
                })
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, Theme.Spacing.space2)
            }

            if let error = viewModel.error {
                Text(error)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.destructive)
            }

            Spacer()
        }
        .padding(Theme.Spacing.space5)
    }

    private var emptyStateHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            HStack(spacing: Theme.Spacing.space3) {
                Rectangle()
                    .fill(Theme.interactivePrimary)
                    .frame(width: 28, height: 3)
                Text("FOOD FOR THE WEEK")
                    .font(Theme.Font.badge)
                    .tracking(1.2)
                    .foregroundColor(Theme.textSecondary)
            }
            Text("Plan your meals")
                .font(Theme.Font.screenTitle)
                .foregroundColor(Theme.textPrimary)
            if viewModel.isCurrentDayAway {
                VacationStatusBadge(
                    text: VacationMealCopy.pausedTitle,
                    systemImage: "pause.circle",
                    tone: .neutral
                )
            }
            Text(viewModel.isCurrentDayAway
                ? "Today is away. A new plan will fill only eligible home days for this week."
                : "Generate a 7-day meal plan based on your saved meals. "
                    + "You can refine it with feedback before finalizing.")
                .font(Theme.Font.body)
                .foregroundColor(Theme.textSecondary)
        }
    }

    // MARK: - Loading State

    @ViewBuilder
    private var loadingState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            ProgressView()
                .tint(Theme.mealPlan)
                .scaleEffect(1.5)

            Text("Loading meal plan...")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
        }
        .padding(Theme.Spacing.space7)
    }

    // MARK: - Session Content

    @ViewBuilder
    private func sessionContent(_ session: MealPlanSession) -> some View {
        if (viewModel.isEntireWeekAway || viewModel.isMealPlanningPausedForCurrentWeek)
            && !isViewingSavedPlan {
            pausedWeekState(session: session)
        } else if session.isFinalized {
            finalizedContent(session)
        } else if viewModel.isShowingCachedData {
            cachedDraftContent
        } else {
            MealPlanEditingView(viewModel: viewModel)
        }
    }

    // MARK: - Finalized Content (read-only)

    @ViewBuilder
    private func finalizedContent(_: MealPlanSession) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                cacheStatusBanner
                if viewModel.isCurrentDayAway && !isViewingSavedPlan {
                    pausedDayState(session: viewModel.session)
                } else {
                    if isViewingSavedPlan {
                        archivedPlanHeader
                    }
                    if !viewModel.hasVerifiedWeek {
                        VacationNoticeView(
                            text: "Saved plan · week not verified. It is shown as saved assignments, not as a current-week plan.",
                            systemImage: "clock.arrow.circlepath",
                            tone: .warning
                        )
                    }
                    finalizedBadge

                    TodayFocusView(
                        plan: viewModel.visiblePlan,
                        changedSlots: viewModel.changedSlots,
                        prepAheadMealIds: viewModel.prepAheadMealIds,
                        widgetSelection: widgetDaySelection,
                        recipeCache: viewModel.recipeCache,
                        planWeekStartDate: viewModel.verifiedSessionWeekStart,
                        isCurrentWeekVerified: viewModel.isCurrentWeekVerified,
                        awayDayIndices: viewModel.awayDayIndices,
                        isArchivedPlan: isViewingSavedPlan,
                        prepDuringVacationMealIds: viewModel.prepDuringVacationMealIds,
                        onViewSavedPlan: viewSavedPlanAction,
                        now: Date(),
                        calendar: planningCalendar,
                        locale: .current
                    )

                    if !viewModel.isShowingCachedData, !isViewingSavedPlan {
                        SaveToGroceryListButton(viewModel: viewModel)
                        newPlanButton
                    }
                }
            }
            .padding(Theme.Spacing.space4)
            .padding(.bottom, Theme.Spacing.space7)
        }
    }

    @ViewBuilder
    private var cachedDraftContent: some View {
        ScrollView {
            VStack(spacing: 20) {
                cacheStatusBanner
                if !viewModel.hasVerifiedWeek {
                    VacationNoticeView(
                        text: "Saved plan · week not verified. It is shown as saved assignments, not as a current-week plan.",
                        systemImage: "clock.arrow.circlepath",
                        tone: .warning
                    )
                }
                if viewModel.isCurrentDayAway || viewModel.isEntireWeekAway {
                    pausedDayState(session: viewModel.session)
                } else {
                    TodayFocusView(
                        plan: viewModel.visiblePlan,
                        changedSlots: viewModel.changedSlots,
                        prepAheadMealIds: viewModel.prepAheadMealIds,
                        widgetSelection: widgetDaySelection,
                        recipeCache: viewModel.recipeCache,
                        planWeekStartDate: viewModel.verifiedSessionWeekStart,
                        isCurrentWeekVerified: viewModel.isCurrentWeekVerified,
                        awayDayIndices: viewModel.awayDayIndices,
                        isArchivedPlan: false,
                        prepDuringVacationMealIds: viewModel.prepDuringVacationMealIds,
                        onViewSavedPlan: viewSavedPlanAction,
                        now: Date(),
                        calendar: planningCalendar,
                        locale: .current
                    )
                }
            }
            .padding(Theme.Spacing.space4)
            .padding(.bottom, Theme.Spacing.space7)
        }
    }

    @ViewBuilder
    private var cacheStatusBanner: some View {
        if viewModel.isShowingCachedData, let snapshot = viewModel.cachedSnapshot {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Label(cacheStatusText(snapshot), systemImage: "clock.arrow.circlepath")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)

                if let error = viewModel.error {
                    Text(error == "No meal plan found"
                        ? "No current plan was returned. The saved plan is still available."
                        : "Refresh failed. The saved plan is still available.")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                        .accessibilityLabel(error)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.space2)
            .accessibilityIdentifier("meal-plan-cache-status")
        }
    }
}

extension MealPlanView {
    fileprivate var planningCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = viewModel.planningTimeZone
        calendar.locale = .current
        calendar.firstWeekday = 2
        return calendar
    }

    fileprivate var viewSavedPlanAction: (() -> Void)? {
        guard viewModel.session?.isFinalized == true else { return nil }
        return { isViewingSavedPlan = true }
    }

    fileprivate func cacheStatusText(_ snapshot: MealPlanCacheSnapshot) -> String {
        if !viewModel.hasVerifiedWeek {
            return "Saved plan · week not verified"
        }
        if viewModel.snapshotIsForCurrentWeek {
            return "Saved copy · last verified \(formatted(snapshot.verifiedAt))"
        }
        return "Saved week of \(formattedWeek(snapshot.weekStartDate)) · no saved plan for this week"
    }

    @ViewBuilder
    fileprivate func pausedDayState(session: MealPlanSession?) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            VacationStatusBadge(
                text: VacationMealCopy.pausedTitle,
                systemImage: "pause.circle",
                tone: .neutral
            )
            Text(session?.isFinalized == true
                ? "Meal planning is paused today. Saved assignments stay unchanged and are not suggested now."
                : "Meal planning is paused today. Normal meal planning resumes after vacation.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if session?.isFinalized == true {
                Button(VacationMealCopy.savedPlanButton) {
                    isViewingSavedPlan = true
                }
                .buttonStyle(SecondaryButtonStyle())
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("meal-plan-viewSavedPlan")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.space4)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.strokeSubtle, lineWidth: 1)
        )
        .accessibilityIdentifier("meal-plan-paused-today")
    }

    @ViewBuilder
    fileprivate func pausedWeekState(session: MealPlanSession?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                VacationStatusBadge(
                    text: VacationMealCopy.allAwayTitle,
                    systemImage: "pause.circle",
                    tone: .neutral
                )
                Text("No meals will be suggested for away dates. Normal meal planning resumes after vacation.")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if session?.isFinalized == true {
                    Button(VacationMealCopy.savedPlanButton) {
                        isViewingSavedPlan = true
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("meal-plan-viewSavedPlan")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.space5)
        }
        .accessibilityIdentifier("meal-plan-paused-week")
    }

    fileprivate var archivedPlanHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            VacationStatusBadge(
                text: VacationMealCopy.savedPlanLabel,
                systemImage: "archivebox",
                tone: .neutral
            )
            Button("Hide saved plan") {
                isViewingSavedPlan = false
            }
            .buttonStyle(SecondaryButtonStyle())
            .accessibilityIdentifier("meal-plan-hideSavedPlan")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    fileprivate func formatted(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
    }

    fileprivate func formattedWeek(_ date: String?) -> String {
        guard let date, MealPlanWeekDate.isValidMonday(date) else { return "an earlier week" }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.locale = .current
        formatter.dateFormat = "yyyy-MM-dd"
        guard let parsed = formatter.date(from: date) else { return date }
        formatter.setLocalizedDateFormatFromTemplate("MMM d")
        return formatter.string(from: parsed)
    }

    // MARK: - Finalized Badge

    @ViewBuilder
    fileprivate var finalizedBadge: some View {
        HStack(spacing: Theme.Spacing.space2) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(.caption))
                .foregroundColor(Theme.info)
            Text("Finalized")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textPrimary)
        }
        .padding(.horizontal, Theme.Spacing.space2)
        .padding(.vertical, Theme.Spacing.space1)
        .background(Theme.infoFill)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.controlEdge, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
    }

    // MARK: - New Plan Button

    @ViewBuilder
    fileprivate var newPlanButton: some View {
        Button(action: {
            showNewPlanConfirmation = true
        }, label: {
            HStack {
                Image(systemName: "arrow.counterclockwise")
                Text("Start New Plan")
            }
            .frame(maxWidth: .infinity)
        })
        .buttonStyle(SecondaryButtonStyle())
        .padding(.top, Theme.Spacing.space2)
        .alert("Start New Plan?", isPresented: $showNewPlanConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Start Fresh", role: .destructive) {
                viewModel.startNewPlan()
            }
        } message: {
            Text("Are you sure? This will start a fresh meal plan.")
        }
    }

    fileprivate func applyMealPlanWidgetRoute(_ delivery: MealPlanWidgetRouteDelivery) {
        widgetDaySelection = MealPlanDaySelection(
            deliveryId: delivery.id,
            dayIndex: delivery.selectedDayIndex(in: viewModel.session),
            todayDayIndex: delivery.todayDayIndex
        )
        appState.consumeMealPlanWidgetRouteDelivery(id: delivery.id)
    }
}

#Preview("Meal Plan - Empty") {
    MealPlanView(apiClient: MockAPIClient.empty)
        .environmentObject(AppState(vacationViewModel: VacationViewModel(apiClient: MockAPIClient.empty)))
        .preferredColorScheme(.light)
        .background(AppBackground().ignoresSafeArea())
}

#Preview("Meal Plan - With Session") {
    MealPlanView(apiClient: MockAPIClient())
        .environmentObject(AppState(vacationViewModel: VacationViewModel(apiClient: MockAPIClient())))
        .preferredColorScheme(.light)
        .background(AppBackground().ignoresSafeArea())
}
