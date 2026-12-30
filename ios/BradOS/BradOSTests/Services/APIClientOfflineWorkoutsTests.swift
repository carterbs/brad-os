import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite(.serialized)
struct APIClientOfflineWorkoutsTests {
    @Test("prepare posts the camelCase request and maps the server package")
    func prepareWorkout() async throws {
        var capturedRequest: URLRequest?
        let client = try makeClient { request in
            capturedRequest = request
            return try Self.envelope(Self.packageJSON)
        }
        let scope = try makeScope()

        let prepared = try await client.prepareOfflineWorkout(
            id: "workout-a",
            timeZone: "America/New_York",
            scope: scope
        )

        let request = try #require(capturedRequest)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path.hasSuffix("/workouts/workout-a/prepare") == true)
        let body = try requestJSON(request)
        #expect(Set(body.keys) == ["protocolVersion", "timeZone"])
        #expect(body["protocolVersion"] as? Int == 1)
        #expect(body["timeZone"] as? String == "America/New_York")
        #expect(prepared.package.workoutId == "workout-a")
        #expect(prepared.serverPackage.packageId == "package-a-1234")
    }

    @Test("operations posts exact server operations and maps results")
    func submitOperations() async throws {
        var capturedRequest: URLRequest?
        let client = try makeClient { request in
            capturedRequest = request
            return try Self.envelope(Self.operationsResponseJSON)
        }
        let scope = try makeScope()
        let operation = OfflineWorkoutOperation(
            operationId: "op-log",
            workoutId: "workout-a",
            attemptId: "attempt-a",
            writerDeviceId: "phone",
            writerGeneration: 1,
            localSequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench", setId: "bench-1", actualReps: 8, actualWeight: 105,
                status: .completed
            ),
            clientTimestamp: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let response = try await client.submitOfflineOperations(
            workoutId: "workout-a",
            operations: [operation],
            scope: scope,
            preparedPackage: nil,
            expectedRevision: 3
        )

        let request = try #require(capturedRequest)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path.hasSuffix("/workouts/workout-a/operations") == true)
        let body = try requestJSON(request)
        #expect(Set(body.keys) == ["protocolVersion", "operations"])
        let operations = try #require(body["operations"] as? [[String: Any]])
        let first = try #require(operations.first)
        #expect(first["kind"] as? String == "logSet")
        #expect(first["writerId"] as? String == "phone")
        #expect(first["writerDeviceId"] == nil)
        #expect(first["expectedRevision"] as? Int == 3)
        #expect(response.results.first?.status == .accepted)
        #expect(response.results.first?.receipt?.status == .accepted)
    }

    @Test("receipt lookup uses the scoped query and maps the receipt")
    func getOperationReceipt() async throws {
        var capturedRequest: URLRequest?
        let client = try makeClient { request in
            capturedRequest = request
            return try Self.envelope(Self.receiptJSON)
        }

        let receipt = try await client.getOfflineOperation(
            workoutId: "workout-a",
            operationId: "op-complete",
            scope: try makeScope()
        )

        let request = try #require(capturedRequest)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path.hasSuffix("/workouts/workout-a/operations/op-complete") == true)
        let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.first(where: { $0.name == "installationId" })?.value == "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b")
        #expect(query?.first(where: { $0.name == "environment" })?.value == "dev")
        #expect(query?.first(where: { $0.name == "pairingId" })?.value == "pairing-a")
        #expect(receipt.status == .accepted)
        #expect(receipt.serverRevision == 7)
    }

    @Test("409 operation conflicts preserve the server's partial results")
    func decodesConflictDetails() async throws {
        let client = try makeClient(statusCode: 409) { _ in
            Data(Self.conflictEnvelopeJSON.utf8)
        }
        let operation = OfflineWorkoutOperation(
            operationId: "op-log",
            workoutId: "workout-a",
            attemptId: "attempt-a",
            writerDeviceId: "phone",
            writerGeneration: 1,
            localSequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench", setId: "bench-1", actualReps: 8, actualWeight: 105,
                status: .completed
            ),
            clientTimestamp: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let response = try await client.submitOfflineOperations(
            workoutId: "workout-a",
            operations: [operation],
            scope: try makeScope(),
            preparedPackage: nil,
            expectedRevision: 1
        )

        #expect(response.results.first?.status == .accepted)
        #expect(response.results.first?.receipt?.serverRevision == 7)
    }

    private func makeClient(
        statusCode: Int = 200,
        handler: @escaping (URLRequest) throws -> Data
    ) throws -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.setHandler(forPathPrefix: "/offline-tests/workouts/") { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            return (response, try handler(request))
        }
        let session = URLSession(configuration: configuration)
        return APIClient(
            configuration: .init(baseURL: try #require(URL(string: "https://api.example.test/offline-tests"))),
            session: session
        )
    }

    private func makeScope() throws -> OfflineWorkoutScope {
        let baseURL = try #require(URL(string: "https://api.example.test/offline-tests"))
        return try #require(OfflineWorkoutScope(
            installationId: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: baseURL,
            pairingEpoch: "pairing-a"
        ))
    }

    private func requestJSON(_ request: URLRequest) throws -> [String: Any] {
        let data = try requestBody(request)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func requestBody(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func envelope(_ dataJSON: String) throws -> Data {
        Data("{\"success\":true,\"data\":\(dataJSON)}".utf8)
    }

    private static let packageJSON = """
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
          "setId": "bench-1", "setNumber": 1, "targetWeight": 100, "targetReps": 8,
          "status": "pending", "actualWeight": null, "actualReps": null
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
      "effects": [],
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
        "operationId": "op-log",
        "status": "accepted",
        "receipt": {
          "protocolVersion": 1,
          "operationId": "op-log",
          "workoutId": "workout-a",
          "attemptId": "attempt-a",
          "kind": "logSet",
          "status": "accepted",
          "revision": 7,
          "serverReceivedAt": "2026-12-29T13:00:00.000Z",
          "writerId": "phone",
          "writerGeneration": 1,
          "scope": {"installationId": "install-a", "environment": "dev", "pairingId": "pairing-a"},
          "payloadHash": "hash-1234",
          "workoutStatus": "in_progress"
        }
      }]
    }
    """

    private static let conflictEnvelopeJSON = """
    {
      "success": false,
      "error": {
        "code": "CONFLICT",
        "message": "Offline workout operations could not be fully applied",
        "details": \(operationsResponseJSON)
      }
    }
    """
}
