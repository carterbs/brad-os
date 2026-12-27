import Testing
@testable import BradOSCore

@Suite("BarcodeWalletViewModel")
struct BarcodeWalletViewModelTests {

    @Test("initial state is empty and idle")
    @MainActor
    func initialStateIsEmptyAndIdle() {
        let vm = BarcodeWalletViewModel(apiClient: MockAPIClient.empty)

        #expect(vm.barcodes.isEmpty)
        #expect(vm.isLoading == false)
        #expect(vm.isSaving == false)
        #expect(vm.error == nil)
        #expect(vm.hasSnapshot == false)
    }

    @Test("loads a scoped snapshot before network refresh")
    @MainActor
    func loadsCachedSnapshotInitially() {
        let cachedBarcodes = [makeBarcode(id: "cached", label: "Gym", value: "123")]
        let store = MockBarcodeWalletSnapshotStore(snapshot: cachedBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: MockAPIClient.empty, snapshotStore: store)

        #expect(vm.barcodes == cachedBarcodes)
        #expect(vm.hasSnapshot)
        #expect(vm.isUsingCachedSnapshot)
        #expect(vm.isSnapshotPersisted)
        #expect(vm.statusMessage == "Saved on this device.")
    }

    @Test("search matches barcode labels ignoring case and punctuation")
    @MainActor
    func searchBarcodesMatchesIgnoringCaseAndPunctuation() {
        let barcodes = [
            makeBarcode(id: "acme", label: "Acme-Co Rewards", value: "123456789"),
            makeBarcode(id: "library", label: "North Library", value: "987654321")
        ]
        let store = MockBarcodeWalletSnapshotStore(snapshot: barcodes)
        let vm = BarcodeWalletViewModel(apiClient: MockAPIClient.empty, snapshotStore: store)

        vm.searchText = "aCmE-cO"
        #expect(vm.filteredBarcodes == [barcodes[0]])

        vm.searchText = "ACMECO"
        #expect(vm.filteredBarcodes == [barcodes[0]])

        vm.searchText = "unmatched"
        #expect(vm.filteredBarcodes.isEmpty)

        vm.searchText = "123456789"
        #expect(vm.filteredBarcodes.isEmpty)

        vm.searchText = ""
        #expect(vm.filteredBarcodes == barcodes)
    }

    @Test("successful fetch replaces and persists the snapshot")
    @MainActor
    func loadBarcodesSuccessUpdatesAndPersistsSnapshot() async {
        let mock = MockAPIClient.withDelay(0.1)
        let expectedBarcodes = [
            makeBarcode(id: "barcode-1", label: "Gym", value: "111", barcodeType: .code128),
            makeBarcode(id: "barcode-2", label: "Pool", value: "222", barcodeType: .qr)
        ]
        mock.mockBarcodes = expectedBarcodes
        let store = MockBarcodeWalletSnapshotStore(snapshot: nil)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        async let load: Void = vm.loadBarcodes()
        await Task.yield()
        #expect(vm.isLoading)
        await load

        #expect(vm.isLoading == false)
        #expect(vm.error == nil)
        #expect(vm.barcodes == expectedBarcodes)
        #expect(vm.hasSnapshot)
        #expect(vm.isSnapshotPersisted)
        #expect(store.snapshot == expectedBarcodes)
    }

    @Test("failed refresh keeps the verified snapshot and reports offline state")
    @MainActor
    func loadBarcodesFailureRetainsSnapshot() async {
        let mock = MockAPIClient.failing()
        mock.delay = 0.1
        let priorBarcodes = [makeBarcode(id: "barcode-keep", label: "Before", value: "333")]
        let store = MockBarcodeWalletSnapshotStore(snapshot: priorBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        async let load: Void = vm.loadBarcodes()
        await Task.yield()
        #expect(vm.isLoading)
        await load

        #expect(vm.isLoading == false)
        #expect(vm.error == "Offline. Couldn't refresh barcodes; showing saved cards.")
        #expect(vm.barcodes == priorBarcodes)
        #expect(vm.isOffline)
        #expect(vm.statusMessage == "Offline · showing saved barcodes.")
        #expect(store.snapshot == priorBarcodes)
    }

    @Test("verified empty fetch is different from an unavailable wallet")
    @MainActor
    func emptyFetchCreatesVerifiedEmptySnapshot() async {
        let mock = MockAPIClient.empty
        let store = MockBarcodeWalletSnapshotStore(snapshot: nil)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        await vm.loadBarcodes()

        #expect(vm.hasSnapshot)
        #expect(vm.barcodes.isEmpty)
        #expect(vm.statusMessage == "No saved barcodes.")
        #expect(store.snapshot == [])
    }

    @Test("create success appends to and persists the current snapshot")
    @MainActor
    func createBarcodeSuccessUpdatesSnapshot() async {
        let mock = MockAPIClient.withDelay(0.1)
        let initialBarcodes = [makeBarcode(id: "barcode-1", label: "Gym", value: "111")]
        mock.mockBarcodes = initialBarcodes
        let store = MockBarcodeWalletSnapshotStore(snapshot: initialBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        let didCreate = await vm.createBarcode(
            label: "Office",
            value: "777",
            barcodeType: .code39,
            color: "#AABBCC"
        )

        #expect(didCreate)
        #expect(vm.isSaving == false)
        #expect(vm.error == nil)
        #expect(vm.barcodes.count == initialBarcodes.count + 1)
        #expect(store.snapshot == vm.barcodes)
        #expect(vm.barcodes.last?.label == "Office")
        #expect(vm.barcodes.last?.value == "777")
        #expect(vm.barcodes.last?.barcodeType == .code39)
    }

    @Test("failed create leaves the snapshot unchanged")
    @MainActor
    func createBarcodeFailureKeepsSnapshot() async {
        let mock = MockAPIClient.failing()
        let initialBarcodes = [makeBarcode(id: "barcode-1", label: "Gym", value: "111")]
        let store = MockBarcodeWalletSnapshotStore(snapshot: initialBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        let didCreate = await vm.createBarcode(
            label: "Office",
            value: "777",
            barcodeType: .qr,
            color: "#AABBCC"
        )

        #expect(didCreate == false)
        #expect(vm.error == "Failed to create barcode")
        #expect(vm.barcodes == initialBarcodes)
        #expect(store.snapshot == initialBarcodes)
    }

    @Test("update success replaces the card and persists exact server values")
    @MainActor
    func updateBarcodeSuccessUpdatesSnapshot() async {
        let mock = MockAPIClient.withDelay(0.1)
        let initialBarcodes = [
            makeBarcode(id: "barcode-1", label: "Gym", value: "111"),
            makeBarcode(id: "barcode-2", label: "Library", value: "222", sortOrder: 1)
        ]
        mock.mockBarcodes = initialBarcodes
        let store = MockBarcodeWalletSnapshotStore(snapshot: initialBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        let didUpdate = await vm.updateBarcode(
            id: "barcode-1",
            label: "Updated Gym",
            value: "999",
            barcodeType: .qr,
            color: "#FF00FF"
        )

        #expect(didUpdate)
        #expect(vm.isSaving == false)
        #expect(vm.error == nil)
        #expect(vm.barcodes.first?.label == "Updated Gym")
        #expect(vm.barcodes.first?.value == "999")
        #expect(vm.barcodes.first?.barcodeType == .qr)
        #expect(vm.barcodes.count == 2)
        #expect(store.snapshot == vm.barcodes)
    }

    @Test("failed update leaves the snapshot unchanged")
    @MainActor
    func updateBarcodeFailureKeepsSnapshot() async {
        let mock = MockAPIClient.failing()
        let initialBarcodes = [makeBarcode(id: "barcode-1", label: "Gym", value: "111")]
        let store = MockBarcodeWalletSnapshotStore(snapshot: initialBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        let didUpdate = await vm.updateBarcode(
            id: "barcode-1",
            label: "Gym Updated",
            value: "999",
            barcodeType: .qr,
            color: "#000000"
        )

        #expect(didUpdate == false)
        #expect(vm.error == "Failed to update barcode")
        #expect(vm.barcodes == initialBarcodes)
        #expect(store.snapshot == initialBarcodes)
    }

    @Test("delete success removes the card from the snapshot")
    @MainActor
    func deleteBarcodeSuccessUpdatesSnapshot() async {
        let mock = MockAPIClient.withDelay(0.1)
        let initialBarcodes = [
            makeBarcode(id: "barcode-1", label: "Gym", value: "111"),
            makeBarcode(id: "barcode-2", label: "Library", value: "222", sortOrder: 1)
        ]
        mock.mockBarcodes = initialBarcodes
        let store = MockBarcodeWalletSnapshotStore(snapshot: initialBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        await vm.deleteBarcode(id: "barcode-1")

        #expect(vm.error == nil)
        #expect(vm.isSaving == false)
        #expect(vm.barcodes.map(\.id) == ["barcode-2"])
        #expect(store.snapshot == vm.barcodes)
    }

    @Test("failed delete does not remove a cached card")
    @MainActor
    func deleteBarcodeFailureKeepsSnapshot() async {
        let mock = MockAPIClient.failing()
        let initialBarcodes = [
            makeBarcode(id: "barcode-1", label: "Gym", value: "111"),
            makeBarcode(id: "barcode-2", label: "Library", value: "222", sortOrder: 1)
        ]
        let store = MockBarcodeWalletSnapshotStore(snapshot: initialBarcodes)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        await vm.deleteBarcode(id: "barcode-1")

        #expect(vm.error == "Failed to delete barcode")
        #expect(vm.isSaving == false)
        #expect(vm.barcodes == initialBarcodes)
        #expect(store.snapshot == initialBarcodes)
    }

    @Test("late fetch response cannot replace a newer snapshot")
    @MainActor
    func lateFetchResponseIsIgnored() async {
        let mock = MockAPIClient.empty
        let oldResponse = [makeBarcode(id: "old", label: "Old", value: "111")]
        let latestResponse = [makeBarcode(id: "latest", label: "Latest", value: "222")]
        let store = MockBarcodeWalletSnapshotStore(snapshot: nil)
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)
        mock.barcodesHandler = {
            try await Task.sleep(nanoseconds: 50_000_000)
            return oldResponse
        }

        let oldLoad = Task { await vm.loadBarcodes() }
        await Task.yield()
        mock.barcodesHandler = { latestResponse }
        await vm.loadBarcodes()
        await oldLoad.value

        #expect(vm.barcodes == latestResponse)
        #expect(store.snapshot == latestResponse)
    }

    @Test("late fetch response cannot undo a successful server mutation")
    @MainActor
    func lateFetchCannotUndoMutation() async {
        let initial = makeBarcode(id: "barcode-1", label: "Gym", value: "111")
        let mock = MockAPIClient.empty
        mock.mockBarcodes = [initial]
        let store = MockBarcodeWalletSnapshotStore(snapshot: [initial])
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)
        mock.barcodesHandler = {
            try await Task.sleep(nanoseconds: 50_000_000)
            return [initial]
        }

        let oldLoad = Task { await vm.loadBarcodes() }
        await Task.yield()
        let didCreate = await vm.createBarcode(
            label: "Pool",
            value: "333",
            barcodeType: .code128,
            color: "#AABBCC"
        )
        await oldLoad.value

        #expect(didCreate)
        #expect(vm.barcodes.count == 2)
        #expect(vm.barcodes.last?.label == "Pool")
        #expect(store.snapshot == vm.barcodes)
    }

    @Test("snapshot write failure keeps online cards visible and reports the limit")
    @MainActor
    func snapshotWriteFailureIsReported() async {
        let mock = MockAPIClient.empty
        mock.mockBarcodes = [makeBarcode(id: "barcode-1", label: "Gym", value: "111")]
        let store = MockBarcodeWalletSnapshotStore(snapshot: nil)
        store.failWrites = true
        let vm = BarcodeWalletViewModel(apiClient: mock, snapshotStore: store)

        await vm.loadBarcodes()

        #expect(vm.barcodes.count == 1)
        #expect(vm.hasSnapshot)
        #expect(vm.isSnapshotPersisted == false)
        #expect(vm.cacheWarning != nil)
    }
}

@MainActor
private final class MockBarcodeWalletSnapshotStore: BarcodeWalletSnapshotStore {
    var snapshot: [Barcode]?
    var failWrites = false

    init(snapshot: [Barcode]?) {
        self.snapshot = snapshot
    }

    func loadSnapshot() throws -> [Barcode]? {
        snapshot
    }

    func saveSnapshot(_ barcodes: [Barcode]) throws {
        guard !failWrites else { throw SnapshotStoreTestError.writeFailed }
        snapshot = barcodes
    }
}

private enum SnapshotStoreTestError: Error {
    case writeFailed
}

private func makeBarcode(
    id: String,
    label: String,
    value: String,
    barcodeType: BarcodeType = .code128,
    color: String = "#E879F9",
    sortOrder: Int = 0,
    date: Date = fixedDate()
) -> Barcode {
    Barcode(
        id: id,
        label: label,
        value: value,
        barcodeType: barcodeType,
        color: color,
        sortOrder: sortOrder,
        createdAt: date,
        updatedAt: date
    )
}

private func fixedDate() -> Date {
    Date(timeIntervalSince1970: 1_700_000_000)
}
