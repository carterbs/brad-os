import Foundation
import Testing
@testable import BradOSCore

@Suite("OfflineWorkoutDomain")
struct OfflineWorkoutDomainTests {
    @Test("concurrent wire decoders preserve fractional seconds, offsets and standard timestamps")
    func concurrentWireDates() async throws {
        let bytes = Data("""
        ["2024-01-01T00:00:00.125Z", "2023-12-31T19:00:00-05:00",
         "2024-01-01T05:30:00.125+05:30", "2024-01-01T00:00:00Z"]
        """.utf8)
        let start = Date(timeIntervalSince1970: 1_704_067_200)
        let fractional = start.addingTimeInterval(0.125)
        try await withThrowingTaskGroup(of: [Date].self) { group in
            for _ in 0..<16 {
                group.addTask { try OfflineWorkoutWireCoding.decode([Date].self, from: bytes) }
            }
            for try await dates in group {
                #expect(dates == [fractional, start, fractional, start])
            }
        }
        let canonical = try OfflineWorkoutDigest.canonicalJSONData(fractional)
        #expect(canonical == Data(#""2024-01-01T00:00:00.125Z""#.utf8))
    }

    @Test("malformed wire dates remain invalid between successful reads")
    func invalidWireDates() throws {
        let valid = Data(#""2024-01-01T00:00:00Z""#.utf8)
        let date = try OfflineWorkoutWireCoding.decode(Date.self, from: valid)
        #expect(throws: DecodingError.self) {
            try OfflineWorkoutWireCoding.decode(Date.self, from: Data(#""not-a-date""#.utf8))
        }
        #expect(try OfflineWorkoutWireCoding.decode(Date.self, from: valid) == date)
    }

    @Test("operation timestamps retain server precision after a disk or peer round trip")
    func millisecondReplay() throws {
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000.731)
        let payload = OfflineWorkoutOperationPayload(confirmedVacationRevision: 3, startedAt: timestamp)
        let bytes = try OfflineWorkoutWireCoding.encode(payload)
        let decoded = try OfflineWorkoutWireCoding.decode(OfflineWorkoutOperationPayload.self, from: bytes)
        let start = try #require(decoded.startedAt)
        #expect(abs(start.timeIntervalSince(timestamp)) < 0.0001)
        #expect(decoded.confirmedVacationRevision == 3)
        #expect(try OfflineWorkoutWireCoding.encode(decoded) == bytes)
    }

    @Test("scope normalizes environment and isolates installation, pairing, and account")
    func scopeIsolation() throws {
        let first = try OfflineWorkoutTestFixtures.scope()
        let normalized = try OfflineWorkoutTestFixtures.scope(
            environment: "HTTPS://API.EXAMPLE.TEST/api/dev/"
        )
        let otherPairing = try OfflineWorkoutTestFixtures.scope(
            pairingEpoch: "33333333-3333-3333-3333-333333333333"
        )
        let otherEnvironment = try OfflineWorkoutTestFixtures.scope(
            environment: "https://api.example.test/api/prod"
        )
        let otherAccount = try OfflineWorkoutTestFixtures.scope(accountId: "account-other")

        #expect(first.identifier == normalized.identifier)
        #expect(first.identifier != otherPairing.identifier)
        #expect(first.identifier != otherEnvironment.identifier)
        #expect(first.identifier != otherAccount.identifier)
        #expect(OfflineWorkoutScope(
            installationId: "installation",
            environment: "ftp://api.example.test",
            pairingEpoch: "pairing"
        ) == nil)
    }

    @Test("package validation accepts complete package and rejects duplicates and invalid dates")
    func packageValidation() throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let package = OfflineWorkoutTestFixtures.package(scope: scope)
        try package.validate()
        #expect(try package.computeContentDigest().count == 64)

        let duplicateSets = OfflineWorkoutPackage(
            packageId: "package-duplicate",
            workoutId: "workout-duplicate",
            mesocycleId: "meso",
            planDayId: "day",
            planRevision: 1,
            weekNumber: 1,
            scheduledLocalDate: "2027-01-15",
            scheduledTimeZone: "America/New_York",
            generatedAt: OfflineWorkoutTestFixtures.baseDate,
            sourceScope: scope,
            exercises: [
                OfflineWorkoutPackageExercise(
                    exerciseId: "exercise",
                    name: "Synthetic",
                    order: 0,
                    restSeconds: 60,
                    sets: [
                        OfflineWorkoutPackageSet(id: "same", exerciseId: "exercise", setNumber: 1, targetReps: 5, targetWeight: 50),
                        OfflineWorkoutPackageSet(id: "same", exerciseId: "exercise", setNumber: 2, targetReps: 5, targetWeight: 50)
                    ]
                )
            ]
        )
        do {
            try duplicateSets.validate()
            Issue.record("Expected duplicate set validation failure")
        } catch let error as OfflineWorkoutPackageValidationError {
            #expect(error == .duplicateSetId("same"))
        }

        let invalidDate = OfflineWorkoutPackage(
            packageId: "package-date",
            workoutId: "workout-date",
            mesocycleId: "meso",
            planDayId: "day",
            planRevision: 1,
            weekNumber: 1,
            scheduledLocalDate: "2027-02-30",
            scheduledTimeZone: "America/New_York",
            generatedAt: OfflineWorkoutTestFixtures.baseDate,
            sourceScope: scope,
            exercises: package.exercises
        )
        do {
            try invalidDate.validate()
            Issue.record("Expected invalid local date failure")
        } catch let error as OfflineWorkoutPackageValidationError {
            #expect(error == .invalidLocalDate)
        }
    }

    @Test("operation decoding is additive and fingerprint changes with immutable payload")
    func operationWireCompatibility() throws {
        let legacyJSON = """
        {
          "operationId": "op-1",
          "workoutId": "workout-1",
          "attemptId": "attempt-1",
          "writerDeviceId": "device-1",
          "writerGeneration": 1,
          "localSequence": 1,
          "kind": "start",
          "payload": {},
          "clientTimestamp": "2027-01-15T12:00:00Z"
        }
        """
        let operation = try OfflineWorkoutWireCoding.decode(
            OfflineWorkoutOperation.self,
            from: Data(legacyJSON.utf8)
        )
        try operation.validate()
        #expect(operation.schemaVersion == 1)
        #expect(operation.prerequisites.isEmpty)

        let changed = OfflineWorkoutOperation(
            operationId: operation.operationId,
            workoutId: operation.workoutId,
            attemptId: operation.attemptId,
            writerDeviceId: operation.writerDeviceId,
            writerGeneration: operation.writerGeneration,
            localSequence: operation.localSequence,
            kind: operation.kind,
            payload: OfflineWorkoutOperationPayload(startedAt: OfflineWorkoutTestFixtures.baseDate),
            clientTimestamp: operation.clientTimestamp
        )
        #expect(try operation.computeFingerprint() != changed.computeFingerprint())
    }

    @Test("receipt decoding defaults additive fields and peer custody is not server confirmation")
    func receiptAndPeerCustodyAreDistinct() throws {
        let legacyReceiptJSON = """
        {
          "operationId": "op-1",
          "status": "accepted",
          "serverRevision": 4
        }
        """
        let receipt = try OfflineWorkoutWireCoding.decode(
            OfflineWorkoutReceipt.self,
            from: Data(legacyReceiptJSON.utf8)
        )
        #expect(receipt.schemaVersion == 1)
        #expect(receipt.setMappings.isEmpty)
        #expect(receipt.effects.isEmpty)
        #expect(receipt.hasCompletedMandatoryEffects)

        let scope = try OfflineWorkoutTestFixtures.scope()
        let ack = OfflineWorkoutPeerAcknowledgement(
            scope: scope,
            workoutId: "workout-1",
            attemptId: "attempt-1",
            writerDeviceId: "device-watch",
            writerGeneration: 1,
            highWaterSequence: 1,
            acceptedAt: OfflineWorkoutTestFixtures.baseDate
        )
        let peerOnly = OfflineWorkoutDeliveryRecord(
            operationId: "op-1",
            state: .peerCustodyAccepted,
            peerAcknowledgement: ack
        )
        let serverAccepted = OfflineWorkoutDeliveryRecord(
            operationId: "op-1",
            state: .serverAccepted,
            peerAcknowledgement: ack,
            serverReceiptId: "receipt-1"
        )
        #expect(!peerOnly.isServerConfirmed)
        #expect(serverAccepted.isServerConfirmed)
    }

    @Test("archive integrity detects tampering")
    func archiveIntegrity() throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let archive = try OfflineWorkoutArchive(
            exportedAt: OfflineWorkoutTestFixtures.baseDate,
            scope: scope,
            wasQuarantined: false,
            packages: [],
            attempts: [],
            legacyDrafts: [],
            peerCustodies: []
        )
        try archive.validateIntegrity()

        var object = try #require(
            JSONSerialization.jsonObject(with: OfflineWorkoutWireCoding.encode(archive)) as? [String: Any]
        )
        object["exportedAt"] = "2028-01-01T00:00:00Z"
        let tamperedData = try JSONSerialization.data(withJSONObject: object)
        let tampered = try OfflineWorkoutWireCoding.decode(OfflineWorkoutArchive.self, from: tamperedData)
        #expect(throws: OfflineWorkoutStoreError.archiveIntegrityFailed) {
            try tampered.validateIntegrity()
        }
    }
}
