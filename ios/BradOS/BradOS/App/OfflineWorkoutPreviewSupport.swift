import Foundation
import BradOSCore

@MainActor
enum OfflineWorkoutPreviewSupport {
    static func makeCoordinator() -> PhoneOfflineWorkoutCoordinator {
        guard let scope = OfflineWorkoutScope(
            installationId: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            environment: "https://preview.invalid/api/dev",
            pairingEpoch: "preview"
        ) else {
            preconditionFailure("Invalid preview scope")
        }
        let store = OfflineWorkoutStore(
            scope: scope,
            localDeviceId: "preview-phone",
            storage: OfflineWorkoutMemoryStorage()
        )
        return PhoneOfflineWorkoutCoordinator(
            store: store,
            apiClient: PreviewOfflineWorkoutAPIClient(),
            preparedPackageStore: ServerPreparedPackageStore(storage: OfflineWorkoutMemoryStorage()),
            healthRecorder: PreviewPhoneWorkoutHealthRecorder(),
            healthEffectStore: PhoneWorkoutHealthEffectStore(storage: OfflineWorkoutMemoryStorage()),
            localDeviceId: "preview-phone",
            automaticallyRetries: false
        )
    }
}

private final class PreviewOfflineWorkoutAPIClient: OfflineWorkoutAPIClientProtocol, @unchecked Sendable {
    func getOfflineWorkoutSchedule(startDate: String, endDate: String) async throws -> [Workout] {
        []
    }

    func prepareOfflineWorkout(
        id: String,
        timeZone: String,
        scope: OfflineWorkoutScope
    ) async throws -> PreparedOfflineWorkout {
        throw APIError.notFound("Preview package unavailable")
    }

    func submitOfflineOperations(
        workoutId: String,
        operations: [OfflineWorkoutOperation],
        scope: OfflineWorkoutScope,
        preparedPackage: ServerOfflineWorkoutPackage?,
        expectedRevision: Int
    ) async throws -> OfflineWorkoutOperationsResponse {
        throw APIError.notFound("Preview replay unavailable")
    }

    func getOfflineOperation(
        workoutId: String,
        operationId: String,
        scope: OfflineWorkoutScope
    ) async throws -> OfflineWorkoutReceipt {
        throw APIError.notFound("Preview receipt unavailable")
    }
}

@MainActor
private final class PreviewPhoneWorkoutHealthRecorder: PhoneWorkoutHealthRecording {
    var isAvailable: Bool { false }
    func authorizationStatus() -> PhoneWorkoutHealthAuthorization { .unavailable }
    func requestAuthorization() async throws { throw PhoneWorkoutHealthRecorderError.unavailable }
    func recordWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws {
        throw PhoneWorkoutHealthRecorderError.unavailable
    }
}
