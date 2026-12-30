import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Server offline workout protocol mapping")
struct ServerOfflineWorkoutProtocolTests {
    @Test("prepare response decodes the server package and maps frozen targets")
    func decodesPreparedPackage() throws {
        let response = try OfflineWorkoutWireCoding.decode(
            ServerOfflineWorkoutPrepareResponse.self,
            from: Data(Self.serverPackageJSON.utf8)
        )
        let prepared = try ServerOfflineWorkoutMapper.prepare(
            response,
            scope: try makeScope("https://api.example.test/api/dev")
        )

        #expect(prepared.package.workoutId == "workout-a")
        #expect(prepared.package.packageId == "package-a-1234")
        #expect(prepared.package.planRevision == 2)
        #expect(prepared.package.scheduledLocalDate == "2026-12-29")
        #expect(prepared.package.scheduledTimeZone == "America/New_York")
        #expect(prepared.package.exercises.first?.name == "Bench Press")
        #expect(prepared.package.exercises.first?.sets.first?.id == "bench-1")
        #expect(prepared.package.exercises.first?.sets.first?.targetWeight == 100)
        #expect(prepared.package.exercises.first?.warmupSets.first?.targetWeight == 40)
        #expect(prepared.serverPackage.planDayName == "Lower A")
        #expect(prepared.serverPackage.sourceRevision == "source-rev-1234")
        #expect(prepared.serverScope.environment == "dev")
    }

    @Test("prepare response accepts a wrapped package")
    func decodesWrappedPrepareResponse() throws {
        let json = "{\"package\":\(Self.serverPackageJSON)}"
        let response = try OfflineWorkoutWireCoding.decode(
            ServerOfflineWorkoutPrepareResponse.self,
            from: Data(json.utf8)
        )

        #expect(response.package.packageId == "package-a-1234")
    }

    @Test("scope maps environment and pairing into the server contract")
    func mapsScope() throws {
        let development = try makeScope("http://127.0.0.1:8787/api/dev")
        let production = try makeScope("https://brad-os.web.app/api/prod")

        #expect(ServerOfflineWorkoutMapper.serverScope(from: development).environment == "dev")
        #expect(ServerOfflineWorkoutMapper.serverScope(from: development).pairingId == "pairing-a")
        #expect(ServerOfflineWorkoutMapper.serverScope(from: production).environment == "prod")
    }

    @Test("start operation sends the exact prepared package and server key set")
    func encodesStartOperation() throws {
        let scope = try makeScope("https://api.example.test/api/dev")
        let serverPackage = try OfflineWorkoutWireCoding.decode(
            ServerOfflineWorkoutPackage.self,
            from: Data(Self.serverPackageJSON.utf8)
        )
        let operation = makeOperation(
            id: "op-start",
            kind: .start,
            payload: .init(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        )

        let encoded = try ServerOfflineWorkoutMapper.operation(
            operation,
            scope: scope,
            preparedPackage: serverPackage
        )
        let json = try jsonObject(encoded)

        #expect(Set(json.keys) == [
            "protocolVersion", "operationId", "workoutId", "attemptId", "scope",
            "writerId", "writerGeneration", "localSequence", "expectedRevision",
            "occurredAt", "kind", "payload"
        ])
        let payload = try #require(json["payload"] as? [String: Any])
        #expect(Set(payload.keys) == ["package", "startedAt"])
        let package = try #require(payload["package"] as? [String: Any])
        #expect(package["packageId"] as? String == "package-a-1234")
        #expect(package["planDayName"] as? String == "Lower A")
        #expect(json["writerId"] as? String == "phone")
        #expect(json["scope"] is [String: Any])
    }

    @Test("set operation payloads use exact camelCase server keys")
    func encodesSetOperationPayloads() throws {
        let scope = try makeScope("https://api.example.test/api/dev")
        let log = makeOperation(
            id: "op-log",
            sequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench", setId: "bench-1", actualReps: 8, actualWeight: 105,
                status: .completed
            )
        )
        let add = makeOperation(
            id: "op-add",
            sequence: 3,
            kind: .addSet,
            payload: .init(
                exerciseId: "bench", newSetId: "bench-extra", newSetNumber: 3,
                targetReps: 8, targetWeight: 100
            )
        )
        let reorder = makeOperation(
            id: "op-reorder",
            sequence: 4,
            kind: .reorderExercises,
            payload: .init(exerciseOrder: ["row", "bench"])
        )
        let complete = makeOperation(
            id: "op-complete",
            sequence: 5,
            kind: .complete,
            payload: .init(confirmedRemainingSets: true, completedAt: Date(timeIntervalSince1970: 1_800_001_200))
        )

        let logJSON = try jsonObject(ServerOfflineWorkoutMapper.operation(log, scope: scope))
        let logPayload = try #require(logJSON["payload"] as? [String: Any])
        #expect(Set(logPayload.keys) == ["setId", "actualReps", "actualWeight", "recordedAt"])

        let addJSON = try jsonObject(ServerOfflineWorkoutMapper.operation(add, scope: scope))
        let addPayload = try #require(addJSON["payload"] as? [String: Any])
        #expect(Set(addPayload.keys) == [
            "clientSetId", "exerciseId", "setNumber", "targetReps", "targetWeight"
        ])
        #expect(addPayload["clientSetId"] as? String == "bench-extra")

        let reorderJSON = try jsonObject(ServerOfflineWorkoutMapper.operation(reorder, scope: scope))
        let reorderPayload = try #require(reorderJSON["payload"] as? [String: Any])
        #expect(Set(reorderPayload.keys) == ["exerciseOrder"])

        let completeJSON = try jsonObject(ServerOfflineWorkoutMapper.operation(complete, scope: scope))
        let completePayload = try #require(completeJSON["payload"] as? [String: Any])
        #expect(Set(completePayload.keys) == ["completedAt", "confirmedRemainingSets"])
        #expect(completePayload["confirmedRemainingSets"] as? Bool == true)
    }

    @Test("start fails closed when the exact prepared package is unavailable")
    func startRequiresPreparedPackage() throws {
        let operation = makeOperation(id: "op-start", kind: .start, payload: .init())

        #expect(throws: OfflineWorkoutAPIError.missingPreparedPackageForStart) {
            _ = try ServerOfflineWorkoutMapper.operation(
                operation,
                scope: try makeScope("https://api.example.test/api/dev"),
                preparedPackage: nil
            )
        }
    }

    @Test("server receipt maps mappings, effects, revision and terminal state")
    func mapsAcceptedReceipt() throws {
        let response = try OfflineWorkoutWireCoding.decode(
            ServerOfflineWorkoutOperationsResponse.self,
            from: Data(Self.operationsResponseJSON.utf8)
        )
        let mapped = try ServerOfflineWorkoutMapper.operationsResponse(response)
        let accepted = try #require(mapped.results.first)
        let receipt = try #require(accepted.receipt)

        #expect(accepted.status == .accepted)
        #expect(receipt.status == .accepted)
        #expect(receipt.serverRevision == 7)
        #expect(receipt.isTerminal)
        #expect(receipt.setMappings.first?.clientSetId == "bench-extra")
        #expect(receipt.setMappings.first?.serverSetId == "server-set-9")
        #expect(receipt.effects.first?.status == .completed)
        #expect(receipt.effects.first?.kind == .progression)
        #expect(receipt.hasCompletedMandatoryEffects)
    }

    @Test("operation results preserve replay, conflict, rejection and pending dependency")
    func mapsOperationResultStatuses() throws {
        let response = try OfflineWorkoutWireCoding.decode(
            ServerOfflineWorkoutOperationsResponse.self,
            from: Data(Self.mixedOperationsResponseJSON.utf8)
        )
        let mapped = try ServerOfflineWorkoutMapper.operationsResponse(response)

        #expect(mapped.results.map(\.status) == [
            .accepted, .replayed, .conflict, .rejected, .pendingDependency
        ])
        #expect(mapped.results[1].receipt?.status == .accepted)
        #expect(mapped.results[2].receipt?.status == .conflict)
        #expect(mapped.results[2].receipt?.conflict?.code == .staleRevision)
        #expect(mapped.results[3].receipt?.status == .rejected)
        #expect(mapped.results[3].receipt?.safeErrorCategory == "permanent_validation")
        #expect(mapped.results[4].receipt == nil)
        #expect(mapped.results[4].errorCode == "missing_prerequisite")
    }

    @Test("undoSkipSet is not silently downgraded to another server operation")
    func rejectsUnsupportedOperationKind() throws {
        let operation = makeOperation(
            id: "op-undo-skip",
            kind: .undoSkipSet,
            payload: .init(exerciseId: "bench", setId: "bench-1")
        )

        #expect(throws: OfflineWorkoutAPIError.unsupportedOperationKind("undoSkipSet")) {
            _ = try ServerOfflineWorkoutMapper.operation(
                operation,
                scope: try makeScope("https://api.example.test/api/dev")
            )
        }
    }

    @Test("package encoding preserves explicit nulls required by the server schema")
    func encodesNullablePackageFieldsAsNull() throws {
        let package = ServerOfflineWorkoutPackage(
            protocolVersion: 1,
            schemaVersion: 1,
            packageId: "package-a-1234",
            sourceRevision: "source-rev-1234",
            generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_800_100_000),
            revision: 0,
            workoutId: "workout-a",
            status: "pending",
            mesocycleId: "meso-a",
            planDayId: "day-a",
            weekNumber: 2,
            durationWeeks: nil,
            scheduledDate: "2026-12-29",
            timeZone: nil,
            planDayName: "Lower A",
            exercises: [
                ServerOfflineWorkoutExercise(
                    exerciseId: "bench",
                    exerciseName: "Bench Press",
                    order: 0,
                    restSeconds: 120,
                    warmupSets: [],
                    sets: [
                        ServerOfflineWorkoutSet(
                            setId: "bench-1",
                            setNumber: 1,
                            targetWeight: 100,
                            targetReps: 8,
                            status: "pending",
                            actualWeight: nil,
                            actualReps: nil
                        )
                    ]
                )
            ]
        )

        let json = try jsonObject(package)
        #expect(json["durationWeeks"] is NSNull)
        #expect(json["timeZone"] is NSNull)
        let exercises = try #require(json["exercises"] as? [[String: Any]])
        let sets = try #require(exercises.first?["sets"] as? [[String: Any]])
        #expect(sets.first?["actualWeight"] is NSNull)
        #expect(sets.first?["actualReps"] is NSNull)
    }

    @Test("server wire encoding preserves fractional millisecond timestamps")
    func preservesFractionalTimestamps() throws {
        let generatedAt = Date(timeIntervalSince1970: 1_800_000_000.125)
        let package = ServerOfflineWorkoutPackage(
            protocolVersion: 1,
            schemaVersion: 1,
            packageId: "package-a-1234",
            sourceRevision: "source-rev-1234",
            generatedAt: generatedAt,
            expiresAt: generatedAt.addingTimeInterval(60),
            revision: 0,
            workoutId: "workout-a",
            status: "pending",
            mesocycleId: "meso-a",
            planDayId: "day-a",
            weekNumber: 2,
            durationWeeks: nil,
            scheduledDate: "2026-12-29",
            timeZone: "America/New_York",
            planDayName: "Lower A",
            exercises: []
        )

        let data = try OfflineWorkoutServerWireCoding.makeEncoder().encode(package)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let encoded = try #require(json["generatedAt"] as? String)
        #expect(encoded.contains(".125"))
        let decoded = try OfflineWorkoutWireCoding.decode(
            ServerOfflineWorkoutPackage.self,
            from: data
        )
        #expect(decoded.generatedAt == generatedAt)
    }

    private func makeScope(_ urlString: String) throws -> OfflineWorkoutScope {
        let baseURL = try #require(URL(string: urlString))
        return try #require(OfflineWorkoutScope(
            installationId: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: baseURL,
            pairingEpoch: "pairing-a"
        ))
    }

    private func makeOperation(
        id: String,
        sequence: Int = 1,
        kind: OfflineWorkoutOperationKind,
        payload: OfflineWorkoutOperationPayload
    ) -> OfflineWorkoutOperation {
        OfflineWorkoutOperation(
            operationId: id,
            workoutId: "workout-a",
            attemptId: "attempt-a",
            writerDeviceId: "phone",
            writerGeneration: 1,
            localSequence: sequence,
            kind: kind,
            payload: payload,
            clientTimestamp: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try OfflineWorkoutWireCoding.encode(value)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static let serverPackageJSON = """
    {
      "protocolVersion": 1,
      "schemaVersion": 1,
      "packageId": "package-a-1234",
      "sourceRevision": "source-rev-1234",
      "generatedAt": "2026-12-29T12:00:00.000Z",
      "expiresAt": "2027-01-12T12:00:00.000Z",
      "revision": 2,
      "workoutId": "workout-a",
      "status": "pending",
      "mesocycleId": "meso-a",
      "planDayId": "day-a",
      "weekNumber": 2,
      "durationWeeks": 7,
      "scheduledDate": "2026-12-29",
      "timeZone": "America/New_York",
      "planDayName": "Lower A",
      "exercises": [{
        "exerciseId": "bench",
        "exerciseName": "Bench Press",
        "order": 0,
        "restSeconds": 120,
        "warmupSets": [{"warmupNumber": 1, "targetWeight": 40, "targetReps": 8}],
        "sets": [{
          "setId": "bench-1",
          "setNumber": 1,
          "targetWeight": 100,
          "targetReps": 8,
          "status": "pending",
          "actualWeight": null,
          "actualReps": null
        }]
      }]
    }
    """

    private static let receiptJSON = """
    {
      "protocolVersion": 1,
      "operationId": "op-complete",
      "workoutId": "workout-a",
      "attemptId": "attempt-a",
      "kind": "complete",
      "status": "accepted",
      "revision": 7,
      "serverReceivedAt": "2026-12-29T13:00:00.000Z",
      "writerId": "phone",
      "writerGeneration": 1,
      "scope": {"installationId": "install-a", "environment": "dev", "pairingId": "pairing-a"},
      "payloadHash": "hash-1234",
      "workoutStatus": "completed",
      "mapping": {
        "clientSetId": "bench-extra",
        "setId": "server-set-9",
        "setNumber": 3,
        "exerciseId": "bench"
      },
      "completedAt": "2026-12-29T13:00:00.000Z",
      "effects": [{"effectId": "effect-1", "kind": "progression", "status": "applied"}],
      "remainingPendingSetIds": []
    }
    """

    private static let operationsResponseJSON = """
    {
      "protocolVersion": 1,
      "workoutId": "workout-a",
      "attemptId": "attempt-a",
      "serverRevision": 7,
      "results": [{
        "operationId": "op-complete",
        "status": "accepted",
        "receipt": \(receiptJSON)
      }]
    }
    """

    private static let mixedOperationsResponseJSON = """
    {
      "protocolVersion": 1,
      "workoutId": "workout-a",
      "attemptId": "attempt-a",
      "serverRevision": 8,
      "results": [
        {"operationId": "op-1", "status": "accepted", "receipt": \(receiptJSON)},
        {"operationId": "op-2", "status": "replayed", "receipt": \(receiptJSON)},
        {
          "operationId": "op-3",
          "status": "conflict",
          "error": {"code": "stale_revision", "message": "Revision changed"}
        },
        {
          "operationId": "op-4",
          "status": "rejected",
          "error": {"code": "permanent_validation", "message": "Invalid set"}
        },
        {
          "operationId": "op-5",
          "status": "pending_dependency",
          "error": {"code": "missing_prerequisite", "message": "Waiting for start"}
        }
      ]
    }
    """
}
