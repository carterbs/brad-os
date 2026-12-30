import Foundation

enum WatchOfflineDeviceIdentity {
    static func loadOrCreate(storage: any OfflineWorkoutStorage) -> String? {
        do {
            if let data = try storage.load() {
                guard let rawValue = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      let uuid = UUID(uuidString: rawValue) else {
                    return nil
                }
                return uuid.uuidString.lowercased()
            }
            let identifier = UUID().uuidString.lowercased()
            try storage.save(Data(identifier.utf8))
            return identifier
        } catch {
            return nil
        }
    }

    static func makeDefault(fileManager: FileManager = .default) -> String? {
        guard let storage = try? OfflineWorkoutFileStorage(
            fileName: "watch-installation-id",
            fileManager: fileManager
        ) else { return nil }
        return loadOrCreate(storage: storage)
    }
}

struct WatchOfflineResources {
    let store: OfflineWorkoutStore
    let localDeviceId: String
    let localMetadata: WatchOfflineLocalMetadataStore
}

enum WatchOfflineStoreFactory {
    @MainActor
    static func make(fileManager: FileManager = .default) -> WatchOfflineResources? {
        guard let localDeviceId = WatchOfflineDeviceIdentity.makeDefault(fileManager: fileManager),
              let localMetadata = WatchOfflineLocalMetadataStore.makeDefault(fileManager: fileManager),
              let store = try? OfflineWorkoutStore.makeFileBacked(
                  localDeviceId: localDeviceId,
                  fileManager: fileManager
              ) else {
            return nil
        }
        return WatchOfflineResources(
            store: store,
            localDeviceId: localDeviceId,
            localMetadata: localMetadata
        )
    }
}
