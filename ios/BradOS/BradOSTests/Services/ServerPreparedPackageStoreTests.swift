import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Server prepared package cache")
struct ServerPreparedPackageStoreTests {
    @Test("round-trips the exact server package within its scope")
    func roundTripsWithinScope() throws {
        let storage = OfflineWorkoutMemoryStorage()
        let store = ServerPreparedPackageStore(storage: storage)
        let scope = try makeScope("https://api.example.test/api/dev")
        let package = try makeServerPackage()

        try store.save(package, scope: scope)

        let loaded = try store.package(
            packageId: package.packageId,
            workoutId: package.workoutId,
            scope: scope
        )
        #expect(loaded == package)
    }

    @Test("does not expose packages to another environment scope")
    func isolatesScopes() throws {
        let store = ServerPreparedPackageStore(storage: OfflineWorkoutMemoryStorage())
        let development = try makeScope("https://api.example.test/api/dev")
        let production = try makeScope("https://api.example.test/api/prod")
        let package = try makeServerPackage()
        try store.save(package, scope: development)

        let loaded = try store.package(
            packageId: package.packageId,
            workoutId: package.workoutId,
            scope: production
        )

        #expect(loaded == nil)
    }

    @Test("pruning keeps unexpired Watch packages and protects expired packages backing attempts")
    func prunesObsoletePackages() throws {
        let store = ServerPreparedPackageStore(storage: OfflineWorkoutMemoryStorage())
        let scope = try makeScope("https://api.example.test/api/dev")
        let first = try makeServerPackage(packageId: "package-a-1234", workoutId: "workout-a")
        let second = try makeServerPackage(packageId: "package-b-1234", workoutId: "workout-b")
        try store.save(first, scope: scope)
        try store.save(second, scope: scope)

        try store.prune(keepingPackageIds: [], scope: scope, at: first.expiresAt)
        #expect(try store.package(
            packageId: first.packageId,
            workoutId: first.workoutId,
            scope: scope
        ) == first)

        try store.prune(
            keepingPackageIds: [second.packageId], scope: scope, at: first.expiresAt.addingTimeInterval(1)
        )

        #expect(try store.package(
            packageId: first.packageId,
            workoutId: first.workoutId,
            scope: scope
        ) == nil)
        #expect(try store.package(
            packageId: second.packageId,
            workoutId: second.workoutId,
            scope: scope
        ) == second)
    }

    @Test("corrupt storage fails closed without overwriting recoverable bytes")
    func corruptStorageFailsClosed() throws {
        let storage = OfflineWorkoutMemoryStorage(data: Data("not-json".utf8))
        let store = ServerPreparedPackageStore(storage: storage)
        let scope = try makeScope("https://api.example.test/api/dev")

        #expect(throws: Error.self) {
            _ = try store.package(
                packageId: "package-a-1234",
                workoutId: "workout-a",
                scope: scope
            )
        }
        #expect(storage.rawData() == Data("not-json".utf8))
    }

    private func makeScope(_ urlString: String) throws -> OfflineWorkoutScope {
        let baseURL = try #require(URL(string: urlString))
        return try #require(OfflineWorkoutScope(
            installationId: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: baseURL,
            pairingEpoch: "pairing-a"
        ))
    }

    private func makeServerPackage(
        packageId: String = "package-a-1234",
        workoutId: String = "workout-a"
    ) throws -> ServerOfflineWorkoutPackage {
        let generatedAt = Date(timeIntervalSince1970: 1_799_990_000.125)
        return ServerOfflineWorkoutPackage(
            protocolVersion: 1,
            schemaVersion: 1,
            packageId: packageId,
            sourceRevision: "source-rev-1234",
            generatedAt: generatedAt,
            expiresAt: generatedAt.addingTimeInterval(14 * 24 * 60 * 60),
            revision: 2,
            workoutId: workoutId,
            status: "pending",
            mesocycleId: "meso-a",
            planDayId: "day-a",
            weekNumber: 2,
            durationWeeks: 7,
            scheduledDate: "2026-12-29",
            timeZone: "America/New_York",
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
    }
}
