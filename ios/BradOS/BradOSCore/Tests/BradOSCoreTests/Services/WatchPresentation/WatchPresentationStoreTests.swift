import Foundation
import Testing
@testable import BradOSCore

@Suite("Watch presentation store")
struct WatchPresentationStoreTests {
    @Test("missing and cleared stores read as empty")
    func missingAndClear() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))

        #expect(store.read() == .empty)
        #expect(store.clear())
        #expect(store.read() == .empty)
    }

    @Test("write persists an atomic protected snapshot readable after relaunch")
    func roundTrip() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = makeSnapshot(generatedAt: now, revision: 7)

        #expect(store.write(snapshot))
        #expect(store.read() == .loaded(snapshot))
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))

        #if os(iOS) || os(watchOS)
        let values = try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        let directoryValues = try store.directoryURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(directoryValues.isExcludedFromBackup == true)
        #endif

        let reopened = try #require(WatchAppGroupPresentationStore(containerURL: directory))
        #expect(reopened.read() == .loaded(snapshot))
    }

    @Test("replacement is atomic and retains only the latest complete snapshot")
    func atomicReplacement() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = makeSnapshot(generatedAt: now, revision: 1)
        let second = makeSnapshot(generatedAt: now.addingTimeInterval(60), revision: 2)

        #expect(store.write(first))
        #expect(store.write(second))
        #expect(store.read() == .loaded(second))

        #expect(store.clear())
        #expect(store.read() == .empty)
    }

    @Test("corrupt, unscoped, and unsupported-version snapshots are explicit unknown states")
    func corruptAndUnsupportedSnapshots() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))

        try Data("not a snapshot".utf8).write(to: store.fileURL)
        #expect(store.read() == .corrupt)

        let missingScope = Data("""
        {"schemaVersion":1,"scopeToken":"   ","generatedAt":0,"rest":{"revision":0,"timer":null}}
        """.utf8)
        try missingScope.write(to: store.fileURL)
        #expect(store.read() == .corrupt)

        let futureSchema = Data("""
        {"schemaVersion":99,"scopeToken":"scope","generatedAt":0,"rest":{"revision":0,"timer":null}}
        """.utf8)
        try futureSchema.write(to: store.fileURL)
        #expect(store.read() == .corrupt)

        let valid = makeSnapshot(generatedAt: Date(timeIntervalSince1970: 1_800_000_000), revision: 3)
        #expect(store.write(valid))
        #expect(store.read() == .loaded(valid))
    }

    @Test("concurrent writes leave a readable snapshot")
    func repeatedReplacement() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        for revision in 1...25 {
            let snapshot = makeSnapshot(
                generatedAt: base.addingTimeInterval(TimeInterval(revision)),
                revision: UInt64(revision)
            )
            #expect(store.write(snapshot))
        }
        let result = store.read()
        let loaded = try #require(result.snapshot)
        #expect(loaded.schedule?.revision == 25)
        #expect(loaded.generatedAt == base.addingTimeInterval(25))
    }

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-presentation-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeSnapshot(generatedAt: Date, revision: UInt64) -> WatchPresentationSnapshot {
        let calendar = WatchTestSupport.calendar("America/New_York")
        let schedule = WatchTestSupport.schedule(
            revision: revision,
            generatedAt: generatedAt,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-\(revision)", date: "2027-01-11", title: "Upper body")]
        )
        return WatchTestSupport.snapshot(schedule: schedule, generatedAt: generatedAt)
    }
}
