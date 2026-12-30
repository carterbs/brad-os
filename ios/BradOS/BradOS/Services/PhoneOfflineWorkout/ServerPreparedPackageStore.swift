import Foundation
import BradOSCore

/// Protected cache for the exact server package required by a replayable start operation.
final class ServerPreparedPackageStore: @unchecked Sendable {
    private let storage: OfflineWorkoutStorage?
    private let lock = NSLock()

    init(storage: OfflineWorkoutStorage? = nil) {
        if let storage {
            self.storage = storage
        } else {
            self.storage = try? OfflineWorkoutFileStorage(fileName: "server-packages.json")
        }
    }

    func save(_ package: ServerOfflineWorkoutPackage, scope: OfflineWorkoutScope) throws {
        lock.lock()
        defer { lock.unlock() }
        var document = try loadDocument()
        var scopePackages = document.packagesByScope[scope.identifier] ?? [:]
        scopePackages[package.packageId] = package
        document.packagesByScope[scope.identifier] = scopePackages
        try persist(document)
    }

    func package(
        packageId: String,
        workoutId: String,
        scope: OfflineWorkoutScope
    ) throws -> ServerOfflineWorkoutPackage? {
        lock.lock()
        defer { lock.unlock() }
        let document = try loadDocument()
        guard let package = document.packagesByScope[scope.identifier]?[packageId],
              package.workoutId == workoutId else {
            return nil
        }
        return package
    }

    func packages(matching references: [String: String], scope: OfflineWorkoutScope) throws
        -> [String: ServerOfflineWorkoutPackage] {
        lock.lock()
        defer { lock.unlock() }
        let packages = try loadDocument().packagesByScope[scope.identifier] ?? [:]
        return packages.filter { id, package in references[id] == package.workoutId }
    }

    func prune(keepingPackageIds: Set<String>, scope: OfflineWorkoutScope, at now: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        var document = try loadDocument()
        guard var scopePackages = document.packagesByScope[scope.identifier] else { return }
        let beforeCount = scopePackages.count
        // A disconnected Watch can still start any package we sent it. Its
        // handoff contains the shared projection, not the server's full payload.
        scopePackages = scopePackages.filter { id, package in
            keepingPackageIds.contains(id) || package.expiresAt >= now
        }
        guard scopePackages.count != beforeCount else { return }
        document.packagesByScope[scope.identifier] = scopePackages
        try persist(document)
    }

    func remove(packageId: String, scope: OfflineWorkoutScope) throws {
        lock.lock()
        defer { lock.unlock() }
        var document = try loadDocument()
        guard var scopePackages = document.packagesByScope[scope.identifier],
              scopePackages.removeValue(forKey: packageId) != nil else {
            return
        }
        document.packagesByScope[scope.identifier] = scopePackages
        try persist(document)
    }

    private func loadDocument() throws -> Document {
        guard let storage else { throw OfflineWorkoutStorageError.readFailed }
        guard let data = try storage.load() else { return Document() }
        do {
            return try OfflineWorkoutWireCoding.decode(Document.self, from: data)
        } catch {
            throw OfflineWorkoutStorageError.readFailed
        }
    }

    private func persist(_ document: Document) throws {
        guard let storage else { throw OfflineWorkoutStorageError.writeFailed }
        let data = try OfflineWorkoutServerWireCoding.makeEncoder().encode(document)
        try storage.save(data)
    }

    private struct Document: Codable {
        let schemaVersion: Int
        var packagesByScope: [String: [String: ServerOfflineWorkoutPackage]]

        init(
            schemaVersion: Int = 1,
            packagesByScope: [String: [String: ServerOfflineWorkoutPackage]] = [:]
        ) {
            self.schemaVersion = schemaVersion
            self.packagesByScope = packagesByScope
        }
    }
}
