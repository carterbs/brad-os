import SwiftUI
import BradOSCore

struct HealthRecoveryContent: View {
    let model: HealthExplorerModel
    let data: HealthRecoveryData

    private var notes: [String] {
        var values = data.notes
        for detail in [
            data.sleep,
            data.hrv,
            data.restingHeartRate,
            data.respiratoryRate,
            data.wristTemperature,
        ] {
            if let note = detail.summary.note, !note.isEmpty {
                values.append(note)
            }
        }
        return values
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space5) {
            HealthSleepSummaryCard(model: model, data: data)

            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                SectionHeader(title: "Recovery trends")
                HealthMetricGrid {
                    HealthMetricTile(model: model, metric: .hrv)
                    HealthMetricTile(model: model, metric: .restingHeartRate)
                    HealthMetricTile(model: model, metric: .respiratoryRate)
                    HealthMetricTile(model: model, metric: .wristTemperature)
                }
            }

            HealthCategoryNotesView(notes: notes)
        }
    }
}
