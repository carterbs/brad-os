import SwiftUI
import BradOSCore

struct EquipmentSetupCacheKey: EnvironmentKey {
    static let defaultValue: any EquipmentSetupCaching = NoopEquipmentSetupCache()
}

extension EnvironmentValues {
    var equipmentSetupCache: any EquipmentSetupCaching {
        get { self[EquipmentSetupCacheKey.self] }
        set { self[EquipmentSetupCacheKey.self] = newValue }
    }
}
