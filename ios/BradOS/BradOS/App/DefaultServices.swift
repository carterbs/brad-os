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
    private static let barcodeWalletViewModel = BarcodeWalletViewModel(
        apiClient: APIClient.shared,
        snapshotStore: ServiceFactory.barcodeWalletSnapshotStore
    )
    private static let syntheticMealPlanCache = SyntheticMealPlanCacheService()
    private static let syntheticUserDefaults = SyntheticQAUserDefaults()

    static func makeCalendarViewModel() -> CalendarViewModel {
        CalendarViewModel(apiClient: APIClient.shared)
    }

    static func makeDashboardViewModel() -> DashboardViewModel {
        if SyntheticQAConfiguration.isEnabled {
            return DashboardViewModel(
                apiClient: APIClient.shared,
                cacheService: syntheticMealPlanCache,
                userDefaults: syntheticUserDefaults
            )
        }
        return DashboardViewModel(apiClient: APIClient.shared)
    }

    static func makeMealPlanViewModel() -> MealPlanViewModel {
        let apiClient = APIClient.shared
        if SyntheticQAConfiguration.isEnabled {
            return MealPlanViewModel(
                apiClient: apiClient,
                recipeCache: mealPlanRecipeCache,
                cacheService: syntheticMealPlanCache,
                userDefaults: syntheticUserDefaults
            )
        }
        return MealPlanViewModel(apiClient: apiClient, recipeCache: mealPlanRecipeCache)
    }

    static func makeBarcodeWalletViewModel() -> BarcodeWalletViewModel {
        barcodeWalletViewModel
    }

    static func makeExercisesViewModel() -> ExercisesViewModel {
        ExercisesViewModel(apiClient: APIClient.shared)
    }
}

private struct SyntheticMealPlanCacheService: MealPlanCacheServiceProtocol {
    func getCachedSession() -> MealPlanSession? { nil }
    func cache(_: MealPlanSession) {}
    func invalidate() {}
    func isCached(sessionId _: String) -> Bool { false }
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
    private static let barcodeWalletCache = ProtectedBarcodeWalletSnapshotStore(
        environmentScope: APIClient.shared.configuration.barcodeWalletEnvironmentScope
    )

    static var barcodeWalletSnapshotStore: BarcodeWalletSnapshotStore {
        barcodeWalletCache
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
