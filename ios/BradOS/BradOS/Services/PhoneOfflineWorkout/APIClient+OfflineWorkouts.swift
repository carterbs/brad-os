import Foundation
import BradOSCore

extension APIClient: OfflineWorkoutAPIClientProtocol {
    func getOfflineWorkoutSchedule(
        startDate: String,
        endDate: String
    ) async throws -> [Workout] {
        try await getWorkoutSchedule(startDate: startDate, endDate: endDate)
    }

    func prepareOfflineWorkout(
        id: String,
        timeZone: String,
        scope: OfflineWorkoutScope
    ) async throws -> PreparedOfflineWorkout {
        let request = ServerOfflineWorkoutPrepareRequest(
            protocolVersion: 1,
            timeZone: timeZone
        )
        let response: ServerOfflineWorkoutPrepareResponse = try await post(
            "/workouts/\(id)/prepare",
            body: request,
            encoder: OfflineWorkoutServerWireCoding.makeEncoder()
        )
        invalidateCache(matching: "/workouts")
        return try ServerOfflineWorkoutMapper.prepare(response, scope: scope)
    }

    func submitOfflineOperations(
        workoutId: String,
        operations: [OfflineWorkoutOperation],
        scope: OfflineWorkoutScope,
        preparedPackage: ServerOfflineWorkoutPackage?,
        expectedRevision: Int
    ) async throws -> OfflineWorkoutOperationsResponse {
        let serverOperations = try operations.map { operation in
            try ServerOfflineWorkoutMapper.operation(
                operation,
                scope: scope,
                preparedPackage: preparedPackage,
                expectedRevision: expectedRevision
            )
        }
        let request = ServerOfflineWorkoutOperationsRequest(
            protocolVersion: 1,
            operations: serverOperations
        )
        let response = try await submitServerOperations(
            workoutId: workoutId,
            body: request
        )
        invalidateCache(matching: "/workouts")
        return try ServerOfflineWorkoutMapper.operationsResponse(response)
    }

    func getOfflineOperation(
        workoutId: String,
        operationId: String,
        scope: OfflineWorkoutScope
    ) async throws -> OfflineWorkoutReceipt {
        let response: ServerOfflineWorkoutReceiptResponse = try await get(
            "/workouts/\(workoutId)/operations/\(operationId)",
            queryItems: [
                URLQueryItem(name: "installationId", value: scope.installationId),
                URLQueryItem(
                    name: "environment",
                    value: ServerOfflineWorkoutMapper.serverEnvironment(for: scope.environment)
                ),
                URLQueryItem(name: "pairingId", value: scope.pairingEpoch)
            ]
        )
        return ServerOfflineWorkoutMapper.receipt(from: response.receipt)
    }

    private func submitServerOperations(
        workoutId: String,
        body: ServerOfflineWorkoutOperationsRequest
    ) async throws -> ServerOfflineWorkoutOperationsResponse {
        var request = try buildRequest(
            path: "/workouts/\(workoutId)/operations",
            method: "POST"
        )
        request.httpBody = try OfflineWorkoutServerWireCoding.makeEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await performDataTask(for: request)
        if let httpResponse = response as? HTTPURLResponse,
           httpResponse.statusCode == 409,
           let conflict = try? decoder.decode(
               ServerOfflineWorkoutConflictResponse.self,
               from: data
           ),
           let details = conflict.error.details {
            return details
        }
        try validateResponse(data: data, response: response)
        let envelope = try decoder.decode(
            APIResponse<ServerOfflineWorkoutOperationsResponse>.self,
            from: data
        )
        return envelope.data
    }
}
