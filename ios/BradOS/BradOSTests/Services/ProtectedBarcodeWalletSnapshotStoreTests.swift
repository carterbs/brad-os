import Foundation
import BradOSCore
import Testing
@testable import Brad_OS

@Suite(.serialized)
struct ProtectedBarcodeWalletSnapshotStoreTests {
    @Test("snapshot survives relaunch only in the same installation and API environment")
    @MainActor
    func snapshotIsBoundToInstallationAndEnvironment() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let firstInstallationID = UUID(uuidString: "10000000-0000-0000-0000-000000000001") ?? UUID()
        let card = makeBarcode(id: "gym", label: "Synthetic Gym", value: "QA-00128", type: .code128)

        let devStore = makeStore(
            scope: String(repeating: "a", count: 64),
            supportDirectory: supportDirectory,
            installationID: firstInstallationID
        )
        #expect(try devStore.loadSnapshot() == nil)
        try devStore.saveSnapshot([card])

        let sameEnvironment = makeStore(
            scope: String(repeating: "a", count: 64),
            supportDirectory: supportDirectory,
            installationID: firstInstallationID
        )
        #expect(try sameEnvironment.loadSnapshot() == [card])

        let productionStore = makeStore(
            scope: String(repeating: "b", count: 64),
            supportDirectory: supportDirectory,
            installationID: UUID()
        )
        #expect(try productionStore.loadSnapshot() == nil)

        let switchedBackStore = makeStore(
            scope: String(repeating: "a", count: 64),
            supportDirectory: supportDirectory,
            installationID: UUID()
        )
        #expect(try switchedBackStore.loadSnapshot() == nil)
    }

    @Test("installation reset and unscoped environments do not restore prior cards")
    @MainActor
    func installationResetAndMissingScopeClearSnapshot() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let scope = String(repeating: "c", count: 64)
        let card = makeBarcode(id: "pool", label: "Synthetic Pool", value: "QA-0039", type: .code39)
        let firstInstall = makeStore(scope: scope, supportDirectory: supportDirectory, installationID: UUID())
        try firstInstall.saveSnapshot([card])

        let afterInstallReset = makeStore(scope: scope, supportDirectory: supportDirectory, installationID: UUID())
        #expect(try afterInstallReset.loadSnapshot() == nil)
        #expect(try firstInstall.loadSnapshot() == nil)

        try afterInstallReset.saveSnapshot([card])
        let missingScope = makeStore(scope: nil, supportDirectory: supportDirectory, installationID: UUID())
        #expect(try missingScope.loadSnapshot() == nil)
        #expect(FileManager.default.fileExists(atPath: missingScope.fileURL.path) == false)
    }

    @Test("default installation identity survives relaunch and rejects reset identity")
    @MainActor
    func defaultInstallationIdentityIsStableAndResettable() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let scope = String(repeating: "f", count: 64)
        let card = makeBarcode(id: "gym", label: "Synthetic Gym", value: "QA-00128", type: .code128)
        let firstInstall = ProtectedBarcodeWalletSnapshotStore(
            environmentScope: scope,
            applicationSupportDirectory: supportDirectory
        )

        #expect(try firstInstall.loadSnapshot() == nil)
        try firstInstall.saveSnapshot([card])

        let relaunched = ProtectedBarcodeWalletSnapshotStore(
            environmentScope: scope,
            applicationSupportDirectory: supportDirectory
        )
        #expect(try relaunched.loadSnapshot() == [card])

        try FileManager.default.removeItem(at: firstInstall.installationIDURL)
        let resetInstall = ProtectedBarcodeWalletSnapshotStore(
            environmentScope: scope,
            applicationSupportDirectory: supportDirectory
        )
        #expect(try resetInstall.loadSnapshot() == nil)
    }

    @Test("default installation identity is excluded from backup")
    @MainActor
    func defaultInstallationIdentityIsExcludedFromBackup() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let store = ProtectedBarcodeWalletSnapshotStore(
            environmentScope: String(repeating: "f", count: 64),
            applicationSupportDirectory: supportDirectory
        )

        try store.saveSnapshot([])
        let values = try store.installationIDURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test("invalid or legacy scope data is discarded without migration")
    @MainActor
    func invalidScopeAndLegacyDataAreDiscarded() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let validScope = String(repeating: "d", count: 64)
        let store = makeStore(scope: validScope, supportDirectory: supportDirectory, installationID: UUID())
        try FileManager.default.createDirectory(
            at: store.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{\"barcodes\":[]}".utf8).write(to: store.fileURL)

        #expect(try store.loadSnapshot() == nil)

        let invalidScope = makeStore(scope: "not-a-scoped-environment", supportDirectory: supportDirectory, installationID: UUID())
        #expect(try invalidScope.loadSnapshot() == nil)
        #expect(FileManager.default.fileExists(atPath: invalidScope.fileURL.path) == false)
    }

    @Test("atomic replacement restores the verified card snapshot")
    @MainActor
    func replacementRetainsProtectionAndBackupExclusion() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let store = ProtectedBarcodeWalletSnapshotStore(
            environmentScope: String(repeating: "e", count: 64),
            applicationSupportDirectory: supportDirectory
        )
        let first = makeBarcode(id: "code128", label: "Gym", value: "QA-00128", type: .code128)
        let replacement = makeBarcode(id: "qr", label: "Library", value: "https://synthetic.invalid/member/qr", type: .qr)

        try store.saveSnapshot([first])
        try store.saveSnapshot([replacement])

        #expect(try store.loadSnapshot() == [replacement])
    }

    @Test("atomic replacement keeps snapshot directory excluded from backup")
    @MainActor
    func replacementKeepsSnapshotDirectoryExcludedFromBackup() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let store = makeDefaultStore(supportDirectory: supportDirectory)
        try saveReplacementSnapshot(in: store)

        let directoryValues = try store.fileURL.deletingLastPathComponent()
            .resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(directoryValues.isExcludedFromBackup == true)
    }

    @Test("atomic replacement keeps snapshot file excluded from backup")
    @MainActor
    func replacementKeepsSnapshotFileExcludedFromBackup() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let store = makeDefaultStore(supportDirectory: supportDirectory)
        try saveReplacementSnapshot(in: store)

        let values = try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test("atomic replacement keeps installation identity excluded from backup")
    @MainActor
    func replacementKeepsInstallationIdentityExcludedFromBackup() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let store = makeDefaultStore(supportDirectory: supportDirectory)
        try saveReplacementSnapshot(in: store)

        let values = try store.installationIDURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test("atomic replacement requests complete protection for private wallet files")
    @MainActor
    func replacementRequestsCompleteProtectionForWalletFiles() throws {
        let supportDirectory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let recorder = FileProtectionRecorder()
        let store = makeDefaultStore(supportDirectory: supportDirectory, protectionRecorder: recorder)
        try saveReplacementSnapshot(in: store)

        // The simulator host filesystem does not expose per-file protection metadata.
        #expect(recorder.applied[store.fileURL.deletingLastPathComponent().path] == .complete)
        #expect(recorder.applied[store.fileURL.path] == .complete)
        #expect(recorder.applied[store.installationIDURL.path] == .complete)
    }

    @MainActor
    private func makeStore(
        scope: String?,
        supportDirectory: URL,
        installationID: UUID
    ) -> ProtectedBarcodeWalletSnapshotStore {
        return ProtectedBarcodeWalletSnapshotStore(
            environmentScope: scope,
            applicationSupportDirectory: supportDirectory,
            installationIDProvider: { installationID }
        )
    }

    @MainActor
    private func makeDefaultStore(
        supportDirectory: URL,
        protectionRecorder: FileProtectionRecorder? = nil
    ) -> ProtectedBarcodeWalletSnapshotStore {
        let protectionApplier: ((URL, FileProtectionType) throws -> Void)?
        if let protectionRecorder {
            protectionApplier = { url, protection in
                try protectionRecorder.apply(to: url, protection: protection)
            }
        } else {
            protectionApplier = nil
        }

        return ProtectedBarcodeWalletSnapshotStore(
            environmentScope: String(repeating: "e", count: 64),
            applicationSupportDirectory: supportDirectory,
            fileProtectionApplier: protectionApplier
        )
    }

    @MainActor
    private func saveReplacementSnapshot(in store: ProtectedBarcodeWalletSnapshotStore) throws {
        let first = makeBarcode(id: "code128", label: "Gym", value: "QA-00128", type: .code128)
        let replacement = makeBarcode(id: "qr", label: "Library", value: "https://synthetic.invalid/member/qr", type: .qr)
        try store.saveSnapshot([first])
        try store.saveSnapshot([replacement])
        #expect(try store.loadSnapshot() == [replacement])
    }

    private func makeSupportDirectory() throws -> URL {
        let applicationSupportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        let directory = applicationSupportDirectory
            .appendingPathComponent("BarcodeWalletSnapshotTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

@MainActor
private final class FileProtectionRecorder {
    private(set) var applied: [String: FileProtectionType] = [:]

    func apply(to url: URL, protection: FileProtectionType) throws {
        applied[url.path] = protection
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
    }
}

private func makeBarcode(id: String, label: String, value: String, type: BarcodeType) -> Barcode {
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    return Barcode(
        id: id,
        label: label,
        value: value,
        barcodeType: type,
        color: "#123456",
        sortOrder: 0,
        createdAt: date,
        updatedAt: date
    )
}
