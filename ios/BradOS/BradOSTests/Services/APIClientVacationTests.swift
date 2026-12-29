import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite(.serialized)
struct APIClientVacationTests {
    private func makeClient(
        basePath: String,
        path: String,
        handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.setHandler(forPathPrefix: basePath + path, handler: handler)
        let session = URLSession(configuration: config)
        return APIClient(
            configuration: .init(baseURL: URL(string: "http://test.local\(basePath)")!),
            session: session
        )
    }

    private func response(_ request: URLRequest, status: Int = 200, body: [String: Any]) throws -> (HTTPURLResponse, Data) {
        let url = try #require(request.url)
        let http = try #require(HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        ))
        let envelope: [String: Any]
        if status >= 400 {
            envelope = ["success": false, "error": body]
        } else {
            envelope = ["success": true, "data": body]
        }
        return (http, try JSONSerialization.data(withJSONObject: envelope))
    }

    private func bodyJSON(_ request: URLRequest) throws -> [String: Any] {
        let data: Data
        if let body = request.httpBody {
            data = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                collected.append(buffer, count: count)
            }
            data = collected
        } else {
            data = Data()
        }
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("GET /vacations decodes the verified snapshot")
    func getVacationSnapshot() async throws {
        var captured: URLRequest?
        let client = makeClient(basePath: "/t-get", path: "/vacations") { request in
            captured = request
            return try self.response(request, body: [
                "revision": 3,
                "planningDate": "2027-01-15",
                "planningTimeZone": "America/New_York",
                "verifiedAt": "2027-01-15T15:00:00.000Z",
                "windows": [[
                    "id": "window-1",
                    "startDate": "2027-01-16",
                    "lastAwayDate": "2027-01-24",
                    "scopes": ["training", "meals"]
                ]]
            ])
        }

        let snapshot = try await client.getVacationSnapshot()

        #expect(captured?.httpMethod == "GET")
        #expect(captured?.url?.path == "/t-get/vacations")
        #expect(snapshot.revision == 3)
        #expect(snapshot.windows.first?.id == "window-1")
        #expect(snapshot.windows.first?.scopes == [.training, .meals])
    }

    @Test("vacation preview is read-only and sends only change fields")
    func previewVacation() async throws {
        var capturedBody: [String: Any] = [:]
        let client = makeClient(basePath: "/t-preview", path: "/vacations/preview") { request in
            #expect(request.httpMethod == "POST")
            capturedBody = try self.bodyJSON(request)
            return try self.response(request, body: [
                "action": "create",
                "revision": 3,
                "planningDate": "2027-01-15",
                "planningTimeZone": "America/New_York",
                "verifiedAt": "2027-01-15T15:00:00.000Z",
                "effectiveDate": "2027-01-15",
                "days": 9,
                "returnDate": "2027-01-25",
                "phaseBefore": "off",
                "phaseAfter": "upcoming",
                "windowsBefore": [],
                "windowsAfter": [[
                    "id": "window-1", "startDate": "2027-01-16",
                    "lastAwayDate": "2027-01-24", "scopes": ["training", "meals"]
                ]],
                "targetWindow": [
                    "id": "window-1", "startDate": "2027-01-16",
                    "lastAwayDate": "2027-01-24", "scopes": ["training", "meals"]
                ],
                "training": [
                    "changedDates": [],
                    "pausedDatesBefore": [],
                    "pausedDatesAfter": [],
                    "liftCoverage": "complete",
                    "liftIds": [],
                    "rideIds": [],
                    "inProgressWorkoutIds": [],
                    "rideCoverage": [
                        "status": "complete",
                        "coveredFrom": "2027-01-01",
                        "coveredThrough": "2027-01-31",
                        "unknownDates": [],
                        "verifiedThrough": "2027-01-31",
                        "cacheFetchedAt": "2027-01-15T14:00:00.000Z"
                    ]
                ],
                "meals": [
                    "changedDates": [], "pausedDatesBefore": [], "pausedDatesAfter": [],
                    "weeks": []
                ],
                "unchanged": ["Stored meal plans"]
            ])
        }
        let change = VacationChangeRequest(
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )

        let preview = try await client.previewVacation(change)

        #expect(capturedBody["action"] as? String == "create")
        #expect(capturedBody["startDate"] as? String == "2027-01-16")
        #expect(capturedBody["lastAwayDate"] as? String == "2027-01-24")
        #expect(capturedBody["expectedRevision"] == nil)
        #expect(capturedBody["mutationId"] == nil)
        #expect(preview.days == 9)
        #expect(preview.phaseAfter == .upcoming)
    }

    @Test("vacation mutation sends camelCase idempotency and effective-date fields")
    func mutateVacation() async throws {
        var capturedBody: [String: Any] = [:]
        let client = makeClient(basePath: "/t-mutate", path: "/vacations") { request in
            #expect(request.httpMethod == "POST")
            capturedBody = try self.bodyJSON(request)
            return try self.response(request, body: [
                "revision": 4,
                "planningDate": "2027-01-20",
                "planningTimeZone": "America/New_York",
                "verifiedAt": "2027-01-20T15:00:00.000Z",
                "windows": []
            ])
        }
        let request = VacationMutationRequest(
            expectedRevision: 3,
            mutationId: "mutation-1",
            action: .update,
            windowId: "window-1",
            scopes: [.training],
            effectiveDate: "2027-01-21"
        )

        let snapshot = try await client.mutateVacation(request)

        #expect(capturedBody["expectedRevision"] as? Int == 3)
        #expect(capturedBody["mutationId"] as? String == "mutation-1")
        #expect(capturedBody["action"] as? String == "update")
        #expect(capturedBody["windowId"] as? String == "window-1")
        #expect(capturedBody["scopes"] as? [String] == ["training"])
        #expect(capturedBody["effectiveDate"] as? String == "2027-01-21")
        #expect(snapshot.revision == 4)
    }

    @Test("conflict error preserves the latest verified snapshot details")
    func conflictDetailsPreserved() async throws {
        let client = makeClient(basePath: "/t-conflict", path: "/vacations") { request in
            try self.response(request, status: 409, body: [
                "code": "CONFLICT",
                "message": "Vacation policy changed; review the latest verified revision before saving.",
                "details": [
                    "currentRevision": 4,
                    "snapshot": [
                        "revision": 4,
                        "planningDate": "2027-01-20",
                        "planningTimeZone": "America/New_York",
                        "verifiedAt": "2027-01-20T15:00:00.000Z",
                        "windows": []
                    ]
                ]
            ])
        }
        let request = VacationMutationRequest(
            expectedRevision: 3,
            mutationId: "mutation-1",
            action: .create,
            startDate: "2027-01-21",
            lastAwayDate: "2027-01-22",
            scopes: [.meals]
        )

        do {
            _ = try await client.mutateVacation(request)
            Issue.record("Expected conflict")
        } catch let error as APIError {
            #expect(error.code == .conflict)
            #expect(error.details?.currentRevision == 4)
            #expect(error.details?.snapshot?.revision == 4)
        }
    }

    @Test("dated meal plan endpoints preserve snake_case wire metadata")
    func datedMealPlanWire() async throws {
        var generateBody: [String: Any] = [:]
        let generateClient = makeClient(basePath: "/t-generate", path: "/mealplans/generate") { request in
            generateBody = try self.bodyJSON(request)
            return try self.response(request, body: [
                "session_id": "session-1",
                "week_start": "2027-01-18",
                "policy_revision": 5,
                "away_day_indices": [1, 2],
                "plan": []
            ])
        }
        let generated = try await generateClient.generateMealPlan(
            weekStart: "2027-01-18",
            policyRevision: 5
        )
        #expect(generateBody["week_start"] as? String == "2027-01-18")
        #expect(generateBody["policy_revision"] as? Int == 5)
        #expect(generated.weekStart == "2027-01-18")
        #expect(generated.awayDayIndices == [1, 2])

        var latestURL: URL?
        let latestClient = makeClient(basePath: "/t-latest", path: "/mealplans/latest") { request in
            latestURL = request.url
            return try self.response(request, body: [
                "id": "session-1",
                "week_start": "2027-01-18",
                "policy_revision": 5,
                "away_day_indices": [1, 2],
                "plan": [],
                "meals_snapshot": [],
                "history": [],
                "is_finalized": true,
                "created_at": "2027-01-15T15:00:00.000Z",
                "updated_at": "2027-01-15T15:00:00.000Z"
            ])
        }
        let latest = try await latestClient.getLatestMealPlanSession(weekStart: "2027-01-18")
        let query = URLComponents(url: try #require(latestURL), resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.first(where: { $0.name == "week_start" })?.value == "2027-01-18")
        #expect(latest?.weekStart == "2027-01-18")
        #expect(latest?.policyRevision == 5)
        #expect(latest?.awayDayIndices == [1, 2])

        var critiqueBody: [String: Any] = [:]
        let critiqueClient = makeClient(basePath: "/t-critique", path: "/mealplans/session-1/critique") { request in
            critiqueBody = try self.bodyJSON(request)
            return try self.response(request, body: [
                "plan": [],
                "explanation": "Applied",
                "operations": [],
                "errors": [],
                "week_start": "2027-01-18",
                "policy_revision": 5,
                "away_day_indices": []
            ])
        }
        _ = try await critiqueClient.critiqueMealPlan(
            sessionId: "session-1",
            critique: "Swap Friday",
            policyRevision: 5
        )
        #expect(critiqueBody["critique"] as? String == "Swap Friday")
        #expect(critiqueBody["policy_revision"] as? Int == 5)

        var finalizeBody: [String: Any] = [:]
        let finalizeClient = makeClient(basePath: "/t-finalize", path: "/mealplans/session-1/finalize") { request in
            finalizeBody = try self.bodyJSON(request)
            return try self.response(request, body: [
                "finalized": true,
                "week_start": "2027-01-18",
                "policy_revision": 5,
                "away_day_indices": [1, 2]
            ])
        }
        let finalized = try await finalizeClient.finalizeMealPlan(sessionId: "session-1", policyRevision: 5)
        #expect(finalizeBody["policy_revision"] as? Int == 5)
        #expect(finalized.finalized)
        #expect(finalized.awayDayIndices == [1, 2])
    }
}
