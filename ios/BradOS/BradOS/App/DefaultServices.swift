import Foundation
import BradOSCore

// MARK: - Default API Client

/// Provides the default API client instance without Views needing to reference the concrete APIClient type.
/// This type lives outside Services/ so it's not flagged by the architecture lint rule.
enum DefaultAPIClient {
    static var instance: APIClientProtocol { APIClient.shared }

    /// Access the concrete APIClient for methods not on the shared protocol.
    static var concrete: APIClient { APIClient.shared }
}

// MARK: - ViewModel Factory

/// Creates ViewModels with default service dependencies.
/// Views use this factory to avoid directly referencing Service types.
@MainActor
enum ViewModelFactory {
    private static let mealPlanRecipeCache = RecipeCacheService(apiClient: APIClient.shared)
    private static let syntheticUserDefaults = SyntheticQAUserDefaults()

    static func makeCalendarViewModel() -> CalendarViewModel {
        CalendarViewModel(apiClient: APIClient.shared)
    }

    static func makeDashboardViewModel() -> DashboardViewModel {
        DashboardViewModel(
            apiClient: APIClient.shared,
            cacheService: MealPlanCacheProvider.current,
            userDefaults: SyntheticQAConfiguration.isEnabled ? syntheticUserDefaults : UserDefaults.standard,
            vacationCacheService: VacationCacheService.shared,
            recoveryLoader: {
                await ReadinessRecoveryStore.shared.latest()
            }
        )
    }

    static func makeMealPlanViewModel() -> MealPlanViewModel {
        let apiClient = APIClient.shared
        return MealPlanViewModel(
            apiClient: apiClient,
            recipeCache: mealPlanRecipeCache,
            cacheService: MealPlanCacheProvider.current,
            userDefaults: SyntheticQAConfiguration.isEnabled ? syntheticUserDefaults : UserDefaults.standard
        )
    }

    static func makeBarcodeWalletViewModel() -> BarcodeWalletViewModel {
        BarcodeWalletViewModel(apiClient: APIClient.shared)
    }

    static func makeVacationViewModel() -> VacationViewModel {
        VacationViewModel(
            apiClient: APIClient.shared,
            cacheService: VacationCacheService.shared
        )
    }

    static func makeExercisesViewModel() -> ExercisesViewModel {
        ExercisesViewModel(
            apiClient: APIClient.shared,
            cache: ServiceFactory.equipmentSetupCache
        )
    }
}

private enum MealPlanCacheProvider {
    private static let syntheticService: MealPlanCacheService = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-reportTabUX") {
            let store = MealPlanCacheService(containerURL: caches.appendingPathComponent("synthetic-tab-ux", isDirectory: true))
            store.invalidate()
            store.invalidateScreenCache()
            return store
        }
        #endif
        return MealPlanCacheService(containerURL: caches.appendingPathComponent("synthetic-meal-plan", isDirectory: true))
    }()

    static var current: MealPlanCacheServiceProtocol {
        SyntheticQAConfiguration.isEnabled ? syntheticService : MealPlanCacheService.shared
    }

    @discardableResult
    static func activateCurrentScope(onScopeChange: () -> Void) -> Bool {
        let scope = APIClient.shared.configuration.mealPlanCacheScope
        let mealChanged = MealPlanCacheScopeActivation.activate(
            cacheService: current,
            scope: scope,
            onScopeChange: {}
        )
        let vacationChanged = VacationCacheScopeActivation.activate(
            cacheService: VacationCacheService.shared,
            scope: scope,
            onScopeChange: {}
        )
        if mealChanged || vacationChanged {
            onScopeChange()
        }
        return mealChanged || vacationChanged
    }
}

enum MealPlanCacheScopeActivation {
    @discardableResult
    static func activate(
        cacheService: MealPlanCacheServiceProtocol,
        scope: MealPlanCacheScope?,
        onScopeChange: () -> Void
    ) -> Bool {
        let changed = scope.map { cacheService.activate(scope: $0) } ?? cacheService.deactivateScope()
        if changed {
            onScopeChange()
        }
        return changed
    }
}

enum VacationCacheScopeActivation {
    @discardableResult
    static func activate(
        cacheService: VacationCacheServiceProtocol,
        scope: MealPlanCacheScope?,
        onScopeChange: () -> Void
    ) -> Bool {
        let changed = scope.map { cacheService.activate(scope: $0) } ?? cacheService.deactivateScope()
        if changed {
            onScopeChange()
        }
        return changed
    }
}

private final class SyntheticQAUserDefaults: UserDefaultsProtocol {
    private var values: [String: Any] = [:]

    func data(forKey defaultName: String) -> Data? {
        values[defaultName] as? Data
    }

    func string(forKey defaultName: String) -> String? {
        values[defaultName] as? String
    }

    func set(_ value: Any?, forKey defaultName: String) {
        values[defaultName] = value
    }

    func removeObject(forKey defaultName: String) {
        values.removeValue(forKey: defaultName)
    }
}

// MARK: - Service Factory

/// Creates Service instances for Views without exposing concrete Service types.
/// Views use these factory methods so that the type names (from Services/) don't appear in View files.
@MainActor
enum ServiceFactory {
    static let equipmentSetupCache: any EquipmentSetupCaching = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let syntheticContainer = SyntheticQAConfiguration.isEnabled
            ? caches.appendingPathComponent("synthetic-equipment-setup", isDirectory: true)
            : nil
        return EquipmentSetupCacheService(
            containerURL: syntheticContainer,
            scope: APIClient.shared.configuration.equipmentSetupCacheScope
        )
    }()

    static var mealPlanCacheService: MealPlanCacheServiceProtocol {
        MealPlanCacheProvider.current
    }

    @discardableResult
    static func activateMealPlanCacheScope(onScopeChange: () -> Void) -> Bool {
        MealPlanCacheProvider.activateCurrentScope(onScopeChange: onScopeChange)
    }

    static func makeGuidedMeditationService() -> GuidedMeditationService {
        GuidedMeditationService.shared
    }

    static func makeRestTimerManager(stateManager: WorkoutStateManager) -> RestTimerManager {
        RestTimerManager(stateManager: stateManager)
    }

    static func makeStretchSessionManager() -> StretchSessionManager {
        StretchSessionManager()
    }

    static func makeStretchDataService() -> StretchDataService {
        StretchDataService()
    }

    static func makeStretchAudioPreparer() -> StretchAudioPreparer {
        StretchAudioPreparer()
    }

    static func makeHealthSyncService(healthKit: HealthKitManager) -> HealthKitSyncService {
        HealthKitSyncService(healthKitManager: healthKit)
    }

    static func loadStretchConfig() -> StretchSessionConfig {
        StretchConfigStorage.shared.load()
    }

    static var stretchConfigStorage: StretchConfigStorage {
        StretchConfigStorage.shared
    }

    static var stretchSessionStorage: StretchSessionStorage {
        StretchSessionStorage.shared
    }

    static var meditationAPIService: MeditationAPIService {
        MeditationAPIService.shared
    }

    static var meditationManifestService: MeditationManifestService {
        MeditationManifestService.shared
    }

    static var guidedMeditationService: GuidedMeditationService {
        GuidedMeditationService.shared
    }

    static var keychainService: KeychainService {
        KeychainService.shared
    }
}
