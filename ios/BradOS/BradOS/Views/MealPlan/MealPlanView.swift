import SwiftUI
import BradOSCore

/// Main meal plan view managing generation, critique, and finalization
struct MealPlanView: View {
    @State private var showNewPlanConfirmation = false
    @EnvironmentObject var appState: AppState
    @Environment(\.isTabActive) private var isTabActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel: MealPlanViewModel
    @State private var hasFinishedInitialLoad = false
    @State private var loadRevision = 0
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
        #if DEBUG && targetEnvironment(simulator)
        .modifier(TabUXDestinationView(tab: "Meals"))
        #endif
    }

    private var mealPlanContent: some View {
        VStack(spacing: 0) {
            stereoHeader

            ZStack {
                AppBackground()

                switch viewModel.displayState {
                case .loading:
                    loadingState
                        #if DEBUG && targetEnvironment(simulator)
                        .onAppear { TabUXRecorder.shared.didShowLoadingMeals() }
                        #endif
                case .content:
                    if let session = viewModel.session { sessionContent(session) }
                case .paused:
                    pausedWeekState(session: nil)
                case .unavailable:
                    unavailableState
                case .empty:
                    emptyState
                        #if DEBUG && targetEnvironment(simulator)
                        .onAppear { TabUXRecorder.shared.didShowEmptyMeals() }
                        #endif
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: viewModel.displayState == .loading)
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func lifecycleModifiers<Content: View>(_ content: Content) -> some View {
        content
            .task(id: isTabActive ? loadRevision : nil) {
                guard isTabActive else { return }
                await loadMealPlan()
            }
            .onDisappear {
                viewModel.cancelDisplayLoad()
                isViewingSavedPlan = false
            }
            .onChange(of: appState.mealPlanWidgetRouteDelivery) { _, delivery in
                guard isTabActive, hasFinishedInitialLoad, let delivery else { return }
                viewModel.prepareForDisplay(vacationSnapshot: appState.vacationViewModel.snapshot, widgetSessionID: delivery.route?.sessionId)
                if viewModel.isLoading || viewModel.isRefreshing { return }
                applyMealPlanWidgetRoute(delivery)
            }
            .onChange(of: appState.vacationViewModel.snapshot?.revision) { _, _ in
                reloadForVacationChange()
            }
            .onChange(of: appState.vacationViewModel.planningDate) { _, _ in
                reloadForVacationChange()
            }
            .onChange(of: appState.mealPlanShowsSavedPlan) { _, showSavedPlan in
                guard isTabActive, showSavedPlan else { return }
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
                hasFinishedInitialLoad = false
                loadRevision += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: VacationCacheService.scopeDidChangeNotification)) { _ in
                viewModel.updateVacationSnapshot(nil)
                isViewingSavedPlan = false
            }
    }

    private func loadMealPlan() async {
        let vacation = appState.vacationViewModel
        let route = appState.mealPlanWidgetRouteDelivery
        viewModel.prepareForDisplay(vacationSnapshot: vacation.snapshot, widgetSessionID: route?.route?.sessionId)
        if let route, let session = viewModel.session, route.route?.sessionId == session.id {
            applyMealPlanWidgetRoute(route)
        }
        if appState.mealPlanShowsSavedPlan {
            isViewingSavedPlan = true
            appState.mealPlanShowsSavedPlan = false
        }
        await vacation.loadIfNeeded()
        guard !Task.isCancelled else { return }
        if viewModel.vacationSnapshot != vacation.snapshot {
            viewModel.prepareForDisplay(vacationSnapshot: vacation.snapshot)
        }
        await viewModel.loadForDisplay()
        guard !Task.isCancelled else { return }
        #if DEBUG
        if !hasFinishedInitialLoad, ProcessInfo.processInfo.environment["BRAD_OS_FORCE_MEAL_PLAN_REFRESH"] == "1" {
            await viewModel.forceRefresh()
            guard !Task.isCancelled else { return }
        }
        #endif
        hasFinishedInitialLoad = true
        if let delivery = appState.mealPlanWidgetRouteDelivery {
            applyMealPlanWidgetRoute(delivery)
        }
    }

    private func reloadForVacationChange() {
        guard hasFinishedInitialLoad else { return }
        viewModel.cancelDisplayLoad()
        isViewingSavedPlan = false
        loadRevision += 1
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
            .disabled(viewModel.displayState == .loading || viewModel.isRefreshing || viewModel.isSending || viewModel.isFinalizing)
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

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Spacer()
            emptyStateHeader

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

    private var loadingState: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space5) {
                finalizedBadge
                VStack(spacing: Theme.Spacing.space4) {
                    MealDayContent(dayName: "Wednesday", meals: Self.placeholderEntries)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .stereoSection()
                    HStack(spacing: 10) {
                        ForEach(0..<3) { _ in
                            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg)
                                .fill(Theme.neutralFill)
                                .frame(height: 72 + 2 * Theme.Spacing.space2)
                        }
                    }
                }
            }
            .padding(Theme.Spacing.space4)
            .redacted(reason: .placeholder)
            .accessibilityHidden(true)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading meal plan")
        .accessibilityIdentifier("meal-plan-loading")
    }

    // Mirror the focused day without building seven days of buttons or scrolling offscreen chips.
    private static let placeholderEntries = MealPlanFeatureFlags.current.visibleEntries(
        in: MealType.allCases.map { type in
            MealPlanEntry(dayIndex: 0, mealType: type, mealId: nil, mealName: "Planned meal for today")
        } + [MealPlanEntry(dayIndex: 0, mealTrack: .adult, mealType: .breakfast, mealId: nil, mealName: "Adult breakfast")]
    )

    private var unavailableState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            Text(viewModel.isOfflineWithoutSavedData
                ? "No saved meal plan is available on this device. Connect to check the current plan."
                : "Couldn’t load your meal plan.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .accessibilityIdentifier("meal-plan-no-saved-data")
            Button("Try Again") { Task { await viewModel.forceRefresh() } }
                .buttonStyle(SecondaryButtonStyle())
        }
        .padding(Theme.Spacing.space5)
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

    private func finalizedContent(_: MealPlanSession) -> some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space5) {
                if !viewModel.isCurrentWeekVerified { cacheStatusBanner }
                if viewModel.isCurrentDayAway && !isViewingSavedPlan {
                    pausedDayState(session: viewModel.session)
                } else {
                    if isViewingSavedPlan {
                        archivedPlanHeader
                    }
                    if let weekNotice {
                        VacationNoticeView(
                            text: weekNotice,
                            systemImage: "calendar",
                            tone: .info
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

                    if viewModel.isCurrentWeekVerified { cacheStatusBanner }
                    if !viewModel.isShowingCachedData, !isViewingSavedPlan {
                        if let warning = viewModel.shoppingListWarning {
                            GroceryListWarning(message: warning)
                        }
                        SaveToGroceryListButton(viewModel: viewModel)
                        newPlanButton
                    }
                }
            }
            .padding(Theme.Spacing.space4)
            .padding(.bottom, Theme.Spacing.space7)
        }
    }

    private var cachedDraftContent: some View {
        ScrollView {
            VStack(spacing: 20) {
                cacheStatusBanner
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
        if let snapshot = viewModel.cachedSnapshot, viewModel.isShowingCachedData || cacheDetailText != nil {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Label(cacheStatusText(snapshot), systemImage: "clock.arrow.circlepath")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)

                if let detail = cacheDetailText {
                    Text(detail)
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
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

    fileprivate var weekNotice: String? {
        guard !viewModel.isShowingCachedData || isViewingSavedPlan else { return nil }
        return MealPlanSavedPlanCopy.weekNotice(
            weekStart: viewModel.verifiedSessionWeekStart,
            isCurrentWeek: viewModel.isCurrentWeekVerified,
            isFinalized: viewModel.session?.isFinalized == true,
            locale: .current
        )
    }

    fileprivate var cacheDetailText: String? {
        guard viewModel.refreshError != nil || viewModel.isOffline else { return nil }
        return MealPlanSavedPlanCopy.cacheDetail(error: viewModel.refreshError, isOffline: viewModel.isOffline)
    }

    fileprivate func cacheStatusText(_ snapshot: MealPlanCacheSnapshot) -> String {
        MealPlanSavedPlanCopy.cachedStatus(
            weekStart: viewModel.verifiedSessionWeekStart,
            isCurrentWeek: viewModel.isCurrentWeekVerified,
            isFinalized: viewModel.session?.isFinalized == true,
            isOffline: viewModel.isOffline,
            cachedAt: snapshot.verifiedAt,
            locale: .current
        )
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

    // MARK: - Finalized Badge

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
