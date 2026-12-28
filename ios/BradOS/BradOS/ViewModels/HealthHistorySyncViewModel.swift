import Combine
import Foundation
import BradOSCore

/// ViewModel boundary for Health Sync. Views observe this wrapper instead of
/// depending on auth or sync service types directly.
@MainActor
final class HealthHistorySyncViewModel: ObservableObject {
    private let authManager: HealthSyncAuthManager
    private let controller: HealthHistorySyncController
    private var cancellables: Set<AnyCancellable> = []

    init(authManager: HealthSyncAuthManager, controller: HealthHistorySyncController) {
        self.authManager = authManager
        self.controller = controller
        authManager.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
        controller.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
    }

    // Account
    var isSignedIn: Bool { authManager.isSignedIn }
    var email: String? { authManager.email }
    var uid: String? { authManager.uid }
    var isAuthWorking: Bool { authManager.isWorking }
    var authError: String? { authManager.error }

    func signIn(email: String, password: String) async {
        await authManager.signIn(email: email, password: password)
    }

    func signOut() {
        authManager.signOut()
    }

    // History sync
    var localState: HealthHistorySyncState { controller.localState }
    var serverStatus: HealthHistorySyncStatus? { controller.serverStatus }
    var preview: HealthHistoryPreview? { controller.preview }
    var isSyncing: Bool { controller.isSyncing }
    var isRefreshing: Bool { controller.isRefreshing }
    var serverIssue: String? { controller.serverIssue }
    var lastError: String? { controller.lastError }
    var reportingTimeZoneLabel: String { controller.reportingTimeZoneLabel }
    var isEnabled: Bool { controller.isEnabled }
    var syncMode: HealthHistorySyncMode { controller.syncMode }
    var isFreshDeviceTakeover: Bool { controller.isFreshDeviceTakeover }
    var canLeaveScreen: Bool { controller.canLeaveScreen }

    func bindAccount(uid: String?) async {
        await controller.bindAccount(uid: uid)
    }

    func requestAuthorizationAndPreview() async {
        await controller.requestAuthorizationAndPreview()
    }

    func enableAndImport() async {
        await controller.enableAndImport()
    }

    func reenroll() async {
        await controller.reenroll()
    }

    func syncNow() async {
        await controller.syncNow()
    }

    func retryDeletion() async {
        await controller.retryDeletion()
    }

    func disconnect(keepImportedData: Bool) async {
        await controller.disconnect(keepImportedData: keepImportedData)
    }
}
