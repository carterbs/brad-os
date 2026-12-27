import Foundation

/// Stores the last server-verified wallet snapshot for one API environment.
@MainActor
public protocol BarcodeWalletSnapshotStore {
    /// `nil` means no verified snapshot exists; an empty array is a verified empty wallet.
    func loadSnapshot() throws -> [Barcode]?

    /// Replaces the snapshot only after a successful API operation.
    func saveSnapshot(_ barcodes: [Barcode]) throws
}
