import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite(.serialized)
struct APIClientEquipmentSetupTests {
    private func makeClient(
        handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.setHandler(forPathPrefix: "/exercises/exercise-123/equipment-setup", handler: handler)
        let session = URLSession(configuration: config)
        return APIClient(
            configuration: .init(baseURL: URL(string: "http://test.local")!),
            session: session
        )
    }

    private func exerciseResponse(equipmentSetup: [String: Any]? = nil) throws -> Data {
        var exercise: [String: Any] = [
            "id": "exercise-123",
            "name": "Cable Row",
            "weight_increment": 5.0,
            "is_custom": true,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-02T00:00:00Z"
        ]
        if let equipmentSetup {
            exercise["equipment_setup"] = equipmentSetup
        }
        return try JSONSerialization.data(withJSONObject: ["success": true, "data": exercise])
    }

    private func requestBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    @Test("PATCH sends snake_case revisioned setup and decodes the confirmed exercise")
    func patchEquipmentSetup() async throws {
        var capturedRequest: URLRequest?
        let setupPayload: [String: Any] = [
            "schema_version": 1,
            "revision": 2,
            "equipment_label": "Arcadia",
            "cues": [["id": "cue-1", "label": "Pulley", "value": "low mark"]],
            "updated_at": "2026-01-02T00:00:00Z"
        ]
        let client = makeClient { request in
            capturedRequest = request
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, try self.exerciseResponse(equipmentSetup: setupPayload))
        }

        let exercise = try await client.updateExerciseEquipmentSetup(
            id: "exercise-123",
            patch: ExerciseEquipmentSetupPatch(
                expectedRevision: 1,
                equipmentLabel: "Arcadia",
                cues: [EquipmentSetupCue(id: "cue-1", label: "Pulley", value: "low mark")]
            )
        )

        #expect(capturedRequest?.httpMethod == "PATCH")
        #expect(capturedRequest?.url?.path == "/exercises/exercise-123/equipment-setup")
        let request = try #require(capturedRequest)
        let bodyData = try #require(requestBody(request))
        let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["expected_revision"] as? Int == 1)
        #expect(body["equipment_label"] as? String == "Arcadia")
        #expect(exercise.equipmentSetup?.revision == 2)
        #expect(exercise.equipmentSetup?.cues.first?.id == "cue-1")
    }

    @Test("DELETE sends the expected revision and returns the cleared exercise")
    func deleteEquipmentSetup() async throws {
        var capturedRequest: URLRequest?
        let client = makeClient { request in
            capturedRequest = request
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, try self.exerciseResponse())
        }

        let exercise = try await client.deleteExerciseEquipmentSetup(
            id: "exercise-123",
            expectedRevision: 4
        )

        let request = try #require(capturedRequest)
        let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems
        #expect(request.httpMethod == "DELETE")
        #expect(query?.first(where: { $0.name == "expected_revision" })?.value == "4")
        #expect(exercise.equipmentSetup == nil)
    }

    @Test("stale setup writes surface a structured conflict")
    func conflictIsStructured() async {
        let client = makeClient { request in
            let body = try JSONSerialization.data(withJSONObject: [
                "success": false,
                "error": [
                    "code": "CONFLICT",
                    "message": "Equipment setup changed on another device. Reload and try again."
                ]
            ])
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 409,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body)
        }

        do {
            _ = try await client.updateExerciseEquipmentSetup(
                id: "exercise-123",
                patch: ExerciseEquipmentSetupPatch(expectedRevision: 1, equipmentLabel: "Stale", cues: [])
            )
            Issue.record("Expected conflict")
        } catch let error as APIError {
            #expect(error.code == .conflict)
            #expect(error.statusCode == 409)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
