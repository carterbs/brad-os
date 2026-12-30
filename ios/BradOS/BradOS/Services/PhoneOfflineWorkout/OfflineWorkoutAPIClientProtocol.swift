import Foundation
import BradOSCore

enum OfflineWorkoutAPIError: Error, Equatable, LocalizedError {
    case unsupportedOperationKind(String)
    case missingPreparedPackageForStart
    case invalidPrepareResponse
    case invalidReceiptResponse
    case missingReceipt(String)
    case missingOperationPayload(String)
    case invalidOperationPayload(String)
    case unknownOperationResultStatus(String)
    case invalidServerScope

    var errorDescription: String? {
        switch self {
        case .unsupportedOperationKind(let kind):
            return "Offline operation kind is unsupported by the server protocol: \(kind)"
        case .missingPreparedPackageForStart:
            return "The prepared package is unavailable for this start operation."
        case .invalidPrepareResponse:
            return "The server returned an invalid prepared workout package."
        case .invalidReceiptResponse:
            return "The server returned an invalid offline workout receipt."
        case .missingReceipt(let operationId):
            return "The server did not return a receipt for operation \(operationId)."
        case .missingOperationPayload(let operationId):
            return "Offline operation \(operationId) is missing required payload data."
        case .invalidOperationPayload(let detail):
            return "Offline operation payload is invalid: \(detail)"
        case .unknownOperationResultStatus(let status):
            return "Server returned an unknown operation result status: \(status)"
        case .invalidServerScope:
            return "The offline workout scope cannot be represented by the server protocol."
        }
    }
}

enum OfflineWorkoutOperationResultStatus: String, Equatable, Sendable {
    case accepted
    case replayed
    case conflict
    case rejected
    case pendingDependency
}

struct OfflineWorkoutOperationResult: Equatable, Sendable {
    let operationId: String
    let status: OfflineWorkoutOperationResultStatus
    let receipt: OfflineWorkoutReceipt?
    let errorCode: String?
    let errorMessage: String?
}

struct OfflineWorkoutOperationsResponse: Equatable, Sendable {
    let workoutId: String
    let attemptId: String?
    let serverRevision: Int
    let results: [OfflineWorkoutOperationResult]
}

struct PreparedOfflineWorkout: Equatable, Sendable {
    let package: OfflineWorkoutPackage
    let serverPackage: ServerOfflineWorkoutPackage
    let serverScope: ServerOfflineWorkoutScope
}

protocol OfflineWorkoutAPIClientProtocol: Sendable {
    func getOfflineWorkoutSchedule(
        startDate: String,
        endDate: String
    ) async throws -> [Workout]

    func prepareOfflineWorkout(
        id: String,
        timeZone: String,
        scope: OfflineWorkoutScope
    ) async throws -> PreparedOfflineWorkout

    func submitOfflineOperations(
        workoutId: String,
        operations: [OfflineWorkoutOperation],
        scope: OfflineWorkoutScope,
        preparedPackage: ServerOfflineWorkoutPackage?,
        expectedRevision: Int
    ) async throws -> OfflineWorkoutOperationsResponse

    func getOfflineOperation(
        workoutId: String,
        operationId: String,
        scope: OfflineWorkoutScope
    ) async throws -> OfflineWorkoutReceipt
}
