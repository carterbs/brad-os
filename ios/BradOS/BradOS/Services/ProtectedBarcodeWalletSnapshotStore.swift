import Foundation
import BradOSCore

/// Persists a single wallet snapshot in the app's protected, non-backed-up container.
@MainActor
final class ProtectedBarcodeWalletSnapshotStore: BarcodeWalletSnapshotStore {
    private struct Envelope: Codable {
        let formatVersion: Int
        let installationID: UUID
        let environmentScope: String
        let hasSnapshot: Bool
        let barcodes: [Barcode]
    }

    private static let formatVersion = 1
    private static let fileName = "barcode-wallet-snapshot.json"
    private static let installationIDFileName = "installation-id"

    private let fileManager: FileManager
    private let directoryURL: URL
    private let environmentScope: String?
    private let installationIDProvider: (() -> UUID)?
    private let fileProtectionApplier: (URL, FileProtectionType) throws -> Void

    var fileURL: URL {
        directoryURL.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    var installationIDURL: URL {
        directoryURL.appendingPathComponent(Self.installationIDFileName, isDirectory: false)
    }

    init(
        environmentScope: String?,
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default,
        installationIDProvider: (() -> UUID)? = nil,
        fileProtectionApplier: ((URL, FileProtectionType) throws -> Void)? = nil
    ) {
        self.fileManager = fileManager
        let supportDirectory = applicationSupportDirectory ?? Self.defaultApplicationSupportDirectory(fileManager)
        self.directoryURL = supportDirectory.appendingPathComponent("BarcodeWallet", isDirectory: true)
        self.environmentScope = Self.validScope(environmentScope) ? environmentScope : nil
        self.installationIDProvider = installationIDProvider
        self.fileProtectionApplier = fileProtectionApplier ?? { url, protection in
            try fileManager.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        }
    }

    func loadSnapshot() throws -> [Barcode]? {
        guard let environmentScope else {
            try removeSnapshot()
            return nil
        }

        let installationID = try currentInstallationID()

        guard let envelope = try readEnvelope() else {
            try writeEnvelope(
                installationID: installationID,
                environmentScope: environmentScope,
                hasSnapshot: false,
                barcodes: []
            )
            return nil
        }

        guard envelope.installationID == installationID,
              envelope.environmentScope == environmentScope else {
            try writeEnvelope(
                installationID: installationID,
                environmentScope: environmentScope,
                hasSnapshot: false,
                barcodes: []
            )
            return nil
        }

        return envelope.hasSnapshot ? envelope.barcodes : nil
    }

    func saveSnapshot(_ barcodes: [Barcode]) throws {
        guard let environmentScope else {
            try removeSnapshot()
            return
        }

        let installationID = try currentInstallationID()
        try writeEnvelope(
            installationID: installationID,
            environmentScope: environmentScope,
            hasSnapshot: true,
            barcodes: barcodes
        )
    }

    private func currentInstallationID() throws -> UUID {
        if let installationIDProvider {
            return installationIDProvider()
        }

        if fileManager.fileExists(atPath: installationIDURL.path) {
            try applyStorageProtection()
            let data = try Data(contentsOf: installationIDURL)
            if let value = String(data: data, encoding: .utf8),
               let installationID = UUID(uuidString: value.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return installationID
            }
            try fileManager.removeItem(at: installationIDURL)
        }

        let installationID = UUID()
        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        try Data(installationID.uuidString.utf8).write(
            to: installationIDURL,
            options: [.atomic, .completeFileProtection]
        )
        try applyStorageProtection()
        return installationID
    }

    private func readEnvelope() throws -> Envelope? {
        guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
        try applyStorageProtection()

        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.formatVersion == Self.formatVersion,
              Self.validScope(envelope.environmentScope),
              envelope.hasSnapshot || envelope.barcodes.isEmpty else {
            try removeSnapshot()
            return nil
        }
        return envelope
    }

    private func writeEnvelope(
        installationID: UUID,
        environmentScope: String,
        hasSnapshot: Bool,
        barcodes: [Barcode]
    ) throws {
        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )

        let envelope = Envelope(
            formatVersion: Self.formatVersion,
            installationID: installationID,
            environmentScope: environmentScope,
            hasSnapshot: hasSnapshot,
            barcodes: barcodes
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        do {
            let data = try encoder.encode(envelope)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            try applyStorageProtection()
        } catch {
            try? removeSnapshot()
            throw error
        }
    }

    private func applyStorageProtection() throws {
        try fileProtectionApplier(directoryURL, .complete)
        try excludeFromBackup(directoryURL)

        if fileManager.fileExists(atPath: fileURL.path) {
            try fileProtectionApplier(fileURL, .complete)
            try excludeFromBackup(fileURL)
        }

        if fileManager.fileExists(atPath: installationIDURL.path) {
            try fileProtectionApplier(installationIDURL, .complete)
            try excludeFromBackup(installationIDURL)
        }
    }

    private func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }

    private func removeSnapshot() throws {
        if fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.removeItem(at: fileURL)
        }
        if fileManager.fileExists(atPath: directoryURL.path) {
            try applyStorageProtection()
        }
    }

    private static func validScope(_ scope: String?) -> Bool {
        guard let scope, scope.utf8.count == 64 else { return false }
        return scope.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }

    private static func defaultApplicationSupportDirectory(_ fileManager: FileManager) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
    }
}
