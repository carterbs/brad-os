import SwiftUI
import WidgetKit
import UIKit
import BradOSCore
import FirebaseCore
import FirebaseAppCheck

@main
struct BradOSApp: App {
    @StateObject private var appState = AppState()
    @StateObject private var stravaAuthManager = StravaAuthManager()
    @StateObject private var healthKitManager = HealthKitManager()
    @StateObject private var healthKitSyncService: HealthKitSyncService
    @StateObject private var healthHistoryController: HealthHistorySyncController
    @StateObject private var healthHistorySyncViewModel: HealthHistorySyncViewModel
    @StateObject private var watchWorkoutController: WatchWorkoutController
    @StateObject private var workoutStateManager: WorkoutStateManager
    @StateObject private var restTimerManager: RestTimerManager
    @StateObject private var liftingLiveActivityCoordinator: LiftingLiveActivityCoordinator
    @StateObject private var offlineWorkoutCoordinator: PhoneOfflineWorkoutCoordinator

    @State private var launchUXRecorder: LaunchUXRecorder

    @Environment(\.scenePhase) private var scenePhase

    init() {
        _launchUXRecorder = State(initialValue: LaunchUXRecorder(start: .now))
        Theme.configureAppearance()
        ServiceFactory.activateMealPlanCacheScope {
            if !SyntheticQAConfiguration.isEnabled {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        UserDefaults.standard.removeObject(forKey: "mealPlanSessionId")

        let workoutState = WorkoutStateManager()
        _workoutStateManager = StateObject(wrappedValue: workoutState)
        let restTimer = ServiceFactory.makeRestTimerManager(stateManager: workoutState)
        let activityCoordinator = LiftingLiveActivityCoordinator()
        _restTimerManager = StateObject(wrappedValue: restTimer)
        _liftingLiveActivityCoordinator = StateObject(wrappedValue: activityCoordinator)
        let watchController = WatchWorkoutController { completed in
            restTimer.dismiss(forWorkoutId: completed.id)
            workoutState.clearState(for: completed.id)
            let verifiedAt = Date()
            let snapshot = restTimer.latestSnapshot
            Task {
                await activityCoordinator.reconcile(
                    workout: completed,
                    restTimerSnapshot: snapshot,
                    verifiedAt: verifiedAt
                )
            }
        }
        _watchWorkoutController = StateObject(wrappedValue: watchController)
        let isTestHost = Self.configureFirebaseAndTelemetry()
        let offlineCoordinator = Self.makeOfflineCoordinator(watchController)
        offlineCoordinator.restTimer = restTimer
        offlineCoordinator.liveActivityPublisher = activityCoordinator
        _offlineWorkoutCoordinator = StateObject(wrappedValue: offlineCoordinator)
        let legacyState = workoutState.currentState
        let apiBaseURL = APIClient.shared.configuration.baseURL
        Task { @MainActor in
            await offlineCoordinator.bootstrap(apiBaseURL: apiBaseURL)
            if let legacyState {
                await offlineCoordinator.migrateLegacyStates([legacyState])
            }
        }

        let isSyntheticQA = SyntheticQAConfiguration.isEnabled

        // Initialize sync service with shared HealthKitManager
        let hkManager = HealthKitManager()
        let syncService = HealthKitSyncService(healthKitManager: hkManager)
        let historyController = HealthHistorySyncController(
            healthKitManager: hkManager
        )
        _healthKitManager = StateObject(wrappedValue: hkManager)
        _healthKitSyncService = StateObject(wrappedValue: syncService)
        _healthHistoryController = StateObject(wrappedValue: historyController)
        _healthHistorySyncViewModel = StateObject(
            wrappedValue: HealthHistorySyncViewModel(controller: historyController)
        )

        if !isTestHost && !isSyntheticQA {
            Self.configureRecovery(hkManager, syncService, watchController, historyController)
        }
    }

    @MainActor
    private static func configureRecovery(
        _ hkManager: HealthKitManager,
        _ syncService: HealthKitSyncService,
        _ watchController: WatchWorkoutController,
        _ historyController: HealthHistorySyncController
    ) {
        syncService.onMorningPrompt = { [weak watchController] prompt in
            watchController?.morningRatings.send(prompt, via: watchController?.wcSession)
        }
        hkManager.registerBackgroundObservers {
            await syncService.syncForBackground()
            await watchController.morningRatings.flush()
            await historyController.handleBackgroundWake()
        }
        Task { @MainActor in
            await hkManager.prepareBackgroundDelivery()
        }
    }

    @MainActor
    private static func makeOfflineCoordinator(
        _ watchController: WatchWorkoutController
    ) -> PhoneOfflineWorkoutCoordinator {
        let installationID = MealPlanInstallationIdentifier.currentIdentifier()
            ?? UUID().uuidString.lowercased()
        let initialScope = OfflineWorkoutPhoneScopeFactory.makeScope(
            apiBaseURL: APIClient.shared.configuration.baseURL
        )
        let ephemeralStorage = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || SyntheticQAConfiguration.isEnabled
        let offlineStore: OfflineWorkoutStore
        if ephemeralStorage {
            offlineStore = OfflineWorkoutStore(
                scope: initialScope,
                localDeviceId: installationID,
                storage: OfflineWorkoutMemoryStorage()
            )
        } else {
            do {
                offlineStore = try OfflineWorkoutStore.makeFileBacked(
                    scope: initialScope,
                    localDeviceId: installationID
                )
            } catch {
                offlineStore = OfflineWorkoutStore(
                    scope: initialScope,
                    localDeviceId: installationID,
                    storage: FailingOfflineWorkoutStorage()
                )
            }
        }
        return PhoneOfflineWorkoutCoordinator(
            store: offlineStore,
            apiClient: APIClient.shared,
            preparedPackageStore: ServerPreparedPackageStore(),
            healthRecorder: PhoneWorkoutHealthRecorder(),
            healthEffectStore: PhoneWorkoutHealthEffectStore(),
            watchController: watchController,
            localDeviceId: installationID
        )
    }

    private static func configureFirebaseAndTelemetry() -> Bool {
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let isSyntheticQA = SyntheticQAConfiguration.isEnabled
        if !isTestHost && !isSyntheticQA {
            // Configure App Check BEFORE FirebaseApp.configure()
            // Simulators use debug provider, physical devices use DeviceCheck
            #if targetEnvironment(simulator)
            let providerFactory = AppCheckDebugProviderFactory()
            #else
            let providerFactory = DeviceCheckProviderFactory()
            #endif

            AppCheck.setAppCheckProviderFactory(providerFactory)
            FirebaseApp.configure()
        }

        // Synthetic QA can only use its explicit loopback collector.
        TelemetryBootstrap.setup(isSyntheticQA: isSyntheticQA)
        let launchAttributes = TelemetryAttributes(
            operation: .launch,
            outcome: .success,
            target: .iphone,
            source: .ios
        )
        let launchSpan = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .iosAppLaunch,
            kind: .internal,
            attributes: launchAttributes
        ))
        Telemetry.recordEvent(.iosAppLaunch, attributes: launchAttributes, traceContext: launchSpan.traceContext)
        launchSpan.setOutcome(.success)
        launchSpan.end()
        return isTestHost
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.launchUXRecorder, launchUXRecorder)
                .environmentObject(appState)
                .environmentObject(stravaAuthManager)
                .environmentObject(healthKitManager)
                .environmentObject(healthKitSyncService)
                .environmentObject(healthHistorySyncViewModel)
                .environmentObject(watchWorkoutController)
                .environmentObject(workoutStateManager)
                .environmentObject(restTimerManager)
                .environmentObject(liftingLiveActivityCoordinator)
                .environmentObject(offlineWorkoutCoordinator)
                .environment(\.apiClient, APIClient.shared)
                .environment(\.equipmentSetupCache, ServiceFactory.equipmentSetupCache)
                .tint(Theme.interactivePrimary)
                .preferredColorScheme(.light)
                .onAppear {
                    RestTimerManager.configureNotificationHandling(for: restTimerManager)
                    let watchController = watchWorkoutController
                    let activityCoordinator = liftingLiveActivityCoordinator
                    let timerManager = restTimerManager
                    timerManager.hasRestLiveActivity = { [weak activityCoordinator] workoutId in
                        activityCoordinator?.hasActivity(forWorkoutId: workoutId) == true
                    }
                    timerManager.onSnapshotChange = { [weak watchController, weak activityCoordinator, weak timerManager] snapshot in
                        Task { @MainActor in
                            watchController?.sendRestTimerSnapshot(snapshot)
                            await activityCoordinator?.reconcileRestTimer(snapshot)
                            timerManager?.didPublishActivityRestSnapshot(snapshot)
                        }
                    }
                    watchWorkoutController.setRestTimerSnapshotProvider {
                        restTimerManager.latestSnapshot
                    }
                    watchWorkoutController.sendRestTimerSnapshot(restTimerManager.latestSnapshot)
                    restTimerManager.handleSceneActive()
                    if !isSkippingSystemPrompts {
                        RestTimerManager.requestNotificationPermission()
                    }
                    if !SyntheticQAConfiguration.isEnabled {
                        Task {
                            await ServiceFactory.meditationAPIService.uploadPendingSessions()
                        }
                    }
                    appState.vacationViewModel.startPlanningDateMonitor()
                    Task {
                        await appState.vacationViewModel.loadIfNeeded()
                    }
                }
                .onOpenURL { url in
                    handleDeepLink(url)
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: MealPlanCacheService.cacheDidChangeNotification
                    )
                ) { _ in
                    if !SyntheticQAConfiguration.isEnabled {
                        WidgetCenter.shared.reloadAllTimelines()
                    }
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: MealPlanCacheService.scopeDidChangeNotification
                    )
                ) { _ in
                    appState.clearMealPlanWidgetRoute()
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: VacationCacheService.cacheDidChangeNotification
                    )
                ) { _ in
                    if !SyntheticQAConfiguration.isEnabled {
                        WidgetCenter.shared.reloadAllTimelines()
                    }
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: VacationCacheService.scopeDidChangeNotification
                    )
                ) { _ in
                    appState.vacationViewModel.resetForScopeChange()
                    Task {
                        await appState.vacationViewModel.load(forceRefresh: true)
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhaseChange(from: newPhase)
                }
        }
    }

    private func handleDeepLink(_ url: URL) {
        // Handle Strava OAuth callback
        if url.scheme == "bradosapp" && url.host == "strava-callback" {
            stravaAuthManager.handleCallbackURL(url)
            return
        }

        // Handle other deep links
        guard url.scheme == "brados" else { return }
        switch url.host {
        case "mealplan":
            appState.openMealPlan(from: url)
        case "stretch":
            appState.openStretch()
        case "lifting":
            guard let workoutId = LiftingWorkoutActivityRoute.workoutId(from: url) else { return }
            appState.navigateToWorkout(workoutId)
        default:
            break
        }
    }

    private var isSkippingSystemPrompts: Bool {
        #if DEBUG
        SyntheticQAConfiguration.isEnabled
            || ProcessInfo.processInfo.arguments.contains("-skipSystemPrompts")
            || ProcessInfo.processInfo.environment["BRAD_OS_SKIP_SYSTEM_PROMPTS"] == "1"
        #else
        false
        #endif
    }

    private func handleScenePhaseChange(from newPhase: ScenePhase) {
        switch newPhase {
        case .active:
            restTimerManager.handleSceneActive()
            watchWorkoutController.sendRestTimerSnapshot(restTimerManager.latestSnapshot)
            Task {
                await appState.vacationViewModel.refreshForForeground()
                await offlineWorkoutCoordinator.handleForeground(
                    apiBaseURL: APIClient.shared.configuration.baseURL
                )
                if !SyntheticQAConfiguration.isEnabled {
                    await offlineWorkoutCoordinator.prefetchUpcomingWorkouts()
                }
            }
            // App came to foreground - sync if needed
            if !SyntheticQAConfiguration.isEnabled {
                Task {
                    await ServiceFactory.meditationAPIService.uploadPendingSessions()
                }
                Task {
                    await watchWorkoutController.morningRatings.flush()
                    await healthKitSyncService.syncIfNeeded()
                }
                Task {
                    await healthHistoryController.resumeIfNeeded()
                }
            }
        case .background:
            launchUXRecorder.didEnterBackground()
            restTimerManager.handleBackground()
            offlineWorkoutCoordinator.handleBackground()
            // Flush pending telemetry before backgrounding
            TelemetryBootstrap.flush()
        case .inactive:
            restTimerManager.handleBackground()
            offlineWorkoutCoordinator.handleBackground()
        @unknown default:
            break
        }
    }
}

/// Global app state for navigation and shared data
@MainActor
class AppState: ObservableObject {
    @Published var selectedTab: MainTab
    @Published var isShowingLiftingContext: Bool = false
    @Published var isShowingStretch: Bool = false
    @Published var isShowingMeditation: Bool = false
    @Published var isShowingMealPlan: Bool = false
    @Published var mealPlanShowsSavedPlan: Bool = false
    @Published var liftingNavigationPath = NavigationPath()
    @Published private(set) var mealPlanWidgetRouteDelivery: MealPlanWidgetRouteDelivery?
    let vacationViewModel: VacationViewModel

    private let mealPlanCacheService: MealPlanCacheServiceProtocol

    /// Selected workout ID for navigation to workout detail
    @Published var selectedWorkoutId: String?
    @Published private(set) var workoutRouteRevision: UInt64 = 0

    init(
        mealPlanCacheService: MealPlanCacheServiceProtocol? = nil,
        vacationViewModel: VacationViewModel? = nil
    ) {
        self.mealPlanCacheService = mealPlanCacheService ?? ServiceFactory.mealPlanCacheService
        self.vacationViewModel = vacationViewModel ?? ViewModelFactory.makeVacationViewModel()
        let savedWorkoutId = SyntheticQAConfiguration.isEnabled
            ? nil
            : WorkoutStateManager().loadState()?.workoutId
        selectedWorkoutId = savedWorkoutId
        isShowingLiftingContext = savedWorkoutId != nil

        #if DEBUG
        switch ProcessInfo.processInfo.environment["BRAD_OS_INITIAL_TAB"] {
        case "health":
            selectedTab = .health
        case "meals":
            selectedTab = .meals
        case "profile":
            selectedTab = .profile
        default:
            selectedTab = .today
        }
        #else
        selectedTab = .today
        #endif

        if let savedWorkoutId {
            liftingNavigationPath.append(WorkoutDestination(workoutId: savedWorkoutId))
        }
    }

    /// Navigate to a specific workout
    func navigateToWorkout(_ workoutId: String) {
        clearContextNavigation()
        selectedWorkoutId = workoutId
        workoutRouteRevision &+= 1
        liftingNavigationPath.append(
            WorkoutDestination(workoutId: workoutId, routeRevision: workoutRouteRevision)
        )
        isShowingLiftingContext = true
    }

    func closeLiftingContext() {
        liftingNavigationPath = NavigationPath()
        isShowingLiftingContext = false
    }

    /// Routes every widget delivery, including an identical repeat tap, to the
    /// Meals tab. Undated or invalid links intentionally carry a nil route so
    /// the meal view falls back to its normal current-day selection.
    func openMealPlan(from url: URL) {
        guard
            let route = MealPlanWidgetRoute(url: url),
            mealPlanCacheService.isCurrentScope(token: route.scopeToken)
        else {
            return
        }
        clearContextNavigation()
        mealPlanShowsSavedPlan = false
        selectedTab = .meals
        let now = Date()
        let todayDayIndex = MealPlanDateContext(
            instant: now,
            calendar: .current,
            locale: .current
        ).dayIndex
        mealPlanWidgetRouteDelivery = MealPlanWidgetRouteDelivery(
            route: route,
            todayDayIndex: todayDayIndex
        )
    }

    func clearMealPlanWidgetRoute() {
        mealPlanWidgetRouteDelivery = nil
    }

    func openStretch() {
        clearContextNavigation()
        isShowingStretch = true
    }

    var rootDestination: AppRootDestination {
        if isShowingStretch { return .stretch }
        if isShowingMeditation { return .meditation }
        if isShowingMealPlan { return .mealPlan }
        if isShowingLiftingContext { return .lifting }
        return .mainTabs
    }

    private func clearContextNavigation() {
        liftingNavigationPath = NavigationPath()
        isShowingLiftingContext = false
        isShowingStretch = false
        isShowingMeditation = false
        isShowingMealPlan = false
        mealPlanShowsSavedPlan = false
    }

    func consumeMealPlanWidgetRouteDelivery(id: UUID) {
        guard mealPlanWidgetRouteDelivery?.id == id else { return }
        mealPlanWidgetRouteDelivery = nil
    }
}

enum AppRootDestination: Equatable {
    case stretch
    case meditation
    case mealPlan
    case lifting
    case mainTabs
}

enum MainTab: Hashable {
    case today
    case health
    case meals
    case profile
}

// MARK: - Environment Key for API Client

/// Environment key for injecting the API client
struct APIClientKey: EnvironmentKey {
    static let defaultValue: APIClientProtocol = APIClient.shared
}

extension EnvironmentValues {
    /// The API client for making network requests
    var apiClient: APIClientProtocol {
        get { self[APIClientKey.self] }
        set { self[APIClientKey.self] = newValue }
    }
}
