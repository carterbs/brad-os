import Combine
import Foundation
import BradOSCore

/// ViewModel boundary for Health Sync. Views observe this wrapper instead of
/// depending on sync service types directly.
@MainActor
final class HealthHistorySyncViewModel: ObservableObject {
    private let controller: HealthHistorySyncController
    private var cancellables: Set<AnyCancellable> = []

    init(controller: HealthHistorySyncController) {
        self.controller = controller
        controller.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
    }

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

    func start() async {
        await controller.start()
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
