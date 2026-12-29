import SwiftUI
import BradOSCore

struct HealthCardioContent: View {
    let model: HealthExplorerModel
    let data: HealthCardioData

    private var notes: [String] {
        var values = data.notes
        for detail in [
            data.steps,
            data.walkingMinutes,
            data.heartRateRecovery,
            data.cardioFitness,
            data.cyclingVO2Max,
        ] {
            if let note = detail.summary.note, !note.isEmpty {
                values.append(note)
            }
        }
        return values
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space5) {
            dailyMovementSection
            fitnessSection
            HealthCategoryNotesView(notes: notes)
        }
    }

    private var dailyMovementSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Daily movement")
            Text("Average per covered day for the selected range. Missing days are not treated as zero.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HealthMetricGrid {
                HealthMetricTile(model: model, metric: .steps)
                HealthMetricTile(model: model, metric: .walkingMinutes)
            }
        }
    }

    private var fitnessSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Heart rate & fitness")
            HealthMetricGrid {
                HealthMetricTile(model: model, metric: .heartRateRecovery)
                HealthMetricTile(model: model, metric: .cardioFitness)
                HealthMetricTile(model: model, metric: .cyclingVO2Max)
            }
            Text("Apple Health cardio fitness and the BradOS cycling VO₂ estimate are separate measurements and are never blended.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
