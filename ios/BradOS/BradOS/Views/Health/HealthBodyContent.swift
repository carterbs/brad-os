import SwiftUI
import BradOSCore

struct HealthBodyContent: View {
    let model: HealthExplorerModel
    let data: HealthBodyData

    private var notes: [String] {
        var values = data.notes
        for detail in [data.weight, data.bodyFat, data.leanMass] {
            if let note = detail.summary.note, !note.isEmpty {
                values.append(note)
            }
        }
        return values
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space5) {
            HealthWeightSummaryCard(model: model, data: data)

            if let composition = data.composition {
                HealthBodyCompositionBreakdownView(
                    composition: composition,
                    timeZone: data.window.timeZone
                )
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                SectionHeader(title: "Measurements")
                HealthMetricGrid {
                    HealthMetricTile(model: model, metric: .bodyFat)
                    HealthMetricTile(model: model, metric: .leanMass)
                }
            }

            HealthCategoryNotesView(notes: notes)
        }
    }
}
