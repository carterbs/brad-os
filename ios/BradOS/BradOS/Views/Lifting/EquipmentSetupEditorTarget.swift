import Foundation
import BradOSCore

struct EquipmentSetupEditorTarget: Identifiable {
    let exerciseId: String
    let exerciseName: String
    let setup: EquipmentSetup?

    var id: String { exerciseId }
}
