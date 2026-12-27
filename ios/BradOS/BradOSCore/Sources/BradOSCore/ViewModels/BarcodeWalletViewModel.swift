import Foundation

/// ViewModel for the Barcode Wallet feature.
/// Keeps the last server-verified snapshot available while refreshing or offline.
@MainActor
public final class BarcodeWalletViewModel: ObservableObject {
    // MARK: - Published State

    @Published public private(set) var barcodes: [Barcode] = []
    @Published public var searchText = ""
    @Published public private(set) var isLoading = false
    @Published public private(set) var error: String?
    @Published public private(set) var isSaving = false
    @Published public private(set) var hasSnapshot = false
    @Published public private(set) var isUsingCachedSnapshot = false
    @Published public private(set) var isOffline = false
    @Published public private(set) var isSnapshotPersisted = false
    @Published public private(set) var cacheWarning: String?

    public var filteredBarcodes: [Barcode] {
        let searchTerm = Self.normalizedSearchText(searchText)
        guard !searchTerm.isEmpty else { return barcodes }

        return barcodes.filter { barcode in
            Self.normalizedSearchText(barcode.label).contains(searchTerm)
        }
    }

    public var statusMessage: String? {
        if isLoading {
            return hasSnapshot ? "Refreshing saved barcodes…" : nil
        }
        if isOffline {
            return hasSnapshot ? "Offline · showing saved barcodes." : "Barcodes are unavailable offline."
        }
        if hasSnapshot && snapshotStore != nil && !isSnapshotPersisted {
            return "Barcodes are available, but could not be saved for offline access."
        }
        if isUsingCachedSnapshot {
            return "Saved on this device."
        }
        if hasSnapshot && barcodes.isEmpty {
            return "No saved barcodes."
        }
        return nil
    }

    // MARK: - Dependencies

    private let apiClient: APIClientProtocol
    private let snapshotStore: BarcodeWalletSnapshotStore?
    private var loadGeneration = 0
    private var mutationGeneration = 0

    // MARK: - Initialization

    public init(
        apiClient: APIClientProtocol,
        snapshotStore: BarcodeWalletSnapshotStore? = nil
    ) {
        self.apiClient = apiClient
        self.snapshotStore = snapshotStore

        guard let snapshotStore else { return }
        do {
            guard let cachedBarcodes = try snapshotStore.loadSnapshot() else { return }
            barcodes = Self.sorted(cachedBarcodes)
            hasSnapshot = true
            isUsingCachedSnapshot = true
            isSnapshotPersisted = true
        } catch {
            // Cache failure must not stop an online refresh.
        }
    }

    private static func normalizedSearchText(_ text: String) -> String {
        let foldedText = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return String(foldedText.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func sorted(_ barcodes: [Barcode]) -> [Barcode] {
        barcodes.sorted { $0.sortOrder < $1.sortOrder }
    }

    // MARK: - Data Loading

    public func loadBarcodes() async {
        loadGeneration &+= 1
        let requestGeneration = loadGeneration
        let mutationGenerationAtStart = mutationGeneration
        isLoading = true
        error = nil

        defer {
            if requestGeneration == loadGeneration {
                isLoading = false
            }
        }

        do {
            let fetchedBarcodes = try await apiClient.getBarcodes()
            guard !Task.isCancelled,
                  requestGeneration == loadGeneration,
                  mutationGenerationAtStart == mutationGeneration else { return }

            barcodes = Self.sorted(fetchedBarcodes)
            hasSnapshot = true
            isUsingCachedSnapshot = false
            isOffline = false
            persistSnapshot()
        } catch {
            guard !Task.isCancelled,
                  requestGeneration == loadGeneration,
                  mutationGenerationAtStart == mutationGeneration else { return }

            isOffline = hasSnapshot
            self.error = hasSnapshot
                ? "Offline. Couldn't refresh barcodes; showing saved cards."
                : "Failed to load barcodes"
        }
    }

    // MARK: - CRUD Operations

    public func createBarcode(
        label: String,
        value: String,
        barcodeType: BarcodeType,
        color: String
    ) async -> Bool {
        isSaving = true
        error = nil
        defer { isSaving = false }

        let dto = CreateBarcodeDTO(
            label: label,
            value: value,
            barcodeType: barcodeType,
            color: color,
            sortOrder: barcodes.count
        )

        do {
            let barcode = try await apiClient.createBarcode(dto)
            await applySuccessfulMutation { current in
                Self.sorted(current + [barcode])
            }
            return true
        } catch {
            self.error = "Failed to create barcode"
            return false
        }
    }

    public func updateBarcode(
        id: String,
        label: String? = nil,
        value: String? = nil,
        barcodeType: BarcodeType? = nil,
        color: String? = nil
    ) async -> Bool {
        isSaving = true
        error = nil
        defer { isSaving = false }

        let dto = UpdateBarcodeDTO(
            label: label,
            value: value,
            barcodeType: barcodeType,
            color: color
        )

        do {
            let updated = try await apiClient.updateBarcode(id: id, dto: dto)
            await applySuccessfulMutation { current in
                var updatedBarcodes = current
                if let index = updatedBarcodes.firstIndex(where: { $0.id == id }) {
                    updatedBarcodes[index] = updated
                } else {
                    updatedBarcodes.append(updated)
                }
                return Self.sorted(updatedBarcodes)
            }
            return true
        } catch {
            self.error = "Failed to update barcode"
            return false
        }
    }

    public func deleteBarcode(id: String) async {
        isSaving = true
        error = nil
        defer { isSaving = false }

        do {
            try await apiClient.deleteBarcode(id: id)
            await applySuccessfulMutation { current in
                current.filter { $0.id != id }
            }
        } catch {
            self.error = "Failed to delete barcode"
        }
    }

    private func applySuccessfulMutation(
        update: ([Barcode]) -> [Barcode]
    ) async {
        mutationGeneration &+= 1
        loadGeneration &+= 1
        isLoading = false
        error = nil
        isOffline = false

        guard hasSnapshot else {
            await loadBarcodes()
            return
        }

        barcodes = update(barcodes)
        isUsingCachedSnapshot = false
        persistSnapshot()
    }

    private func persistSnapshot() {
        guard let snapshotStore else {
            isSnapshotPersisted = false
            cacheWarning = nil
            return
        }

        do {
            try snapshotStore.saveSnapshot(barcodes)
            isSnapshotPersisted = true
            cacheWarning = nil
        } catch {
            isSnapshotPersisted = false
            cacheWarning = "The server change succeeded, but the offline copy could not be updated."
        }
    }
}

// MARK: - Preview Support

public extension BarcodeWalletViewModel {
    static var preview: BarcodeWalletViewModel {
        BarcodeWalletViewModel(
            apiClient: MockAPIClient(),
            snapshotStore: PreviewBarcodeWalletSnapshotStore(barcodes: Barcode.mockBarcodes)
        )
    }

    static var empty: BarcodeWalletViewModel {
        BarcodeWalletViewModel(
            apiClient: MockAPIClient.empty,
            snapshotStore: PreviewBarcodeWalletSnapshotStore(barcodes: [])
        )
    }
}

@MainActor
private final class PreviewBarcodeWalletSnapshotStore: BarcodeWalletSnapshotStore {
    private let barcodes: [Barcode]

    init(barcodes: [Barcode]) {
        self.barcodes = barcodes
    }

    func loadSnapshot() throws -> [Barcode]? {
        barcodes
    }

    func saveSnapshot(_: [Barcode]) throws {}
}
