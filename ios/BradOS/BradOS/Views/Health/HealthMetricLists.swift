import SwiftUI
import BradOSCore

struct HealthMetricDatedSampleList: View {
    let samples: [HealthMetricSample]
    let metricID: HealthMetricID
    let timeZone: TimeZone
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var sortedSamples: [HealthMetricSample] {
        samples.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id < rhs.id
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Readings")

            if sortedSamples.isEmpty {
                Text("No dated readings in this range")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.listRowMinHeight, alignment: .leading)
                    .stereoListGroup()
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(sortedSamples.enumerated()), id: \.offset) { index, sample in
                        if index > 0 {
                            Divider().background(Theme.divider)
                        }
                        sampleRow(sample)
                    }
                }
                .stereoListGroup()
            }
        }
    }

    private func sampleRow(_ sample: HealthMetricSample) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2))
        let moment = HealthMetricFormat.sampleMoment(sample.date, timeZone: timeZone)
        let valueText = HealthMetricFormat.value(
            sample.value,
            unit: sample.unit,
            precision: metricID.precision
        )

        return VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            layout {
                Text(valueText)
                    .font(Theme.Font.headline)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: Theme.Spacing.space2)
                }
                Text(moment)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            tags(sample)
            if let source = sample.sourceLabel, !source.isEmpty {
                Text("Source: \(source)")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let workout = sample.relatedWorkoutTitle, !workout.isEmpty {
                Text("Workout: \(workout)")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let method = sample.method, !method.isEmpty {
                Text("Method: \(method)")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let note = sample.note, !note.isEmpty {
                Text(note)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(for: sample, moment: moment, valueText: valueText))
    }

    @ViewBuilder
    private func tags(_ sample: HealthMetricSample) -> some View {
        if sample.isDerived || sample.isPartial {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Spacing.space1) { tagItems(sample) }
                VStack(alignment: .leading, spacing: Theme.Spacing.space1) { tagItems(sample) }
            }
        }
    }

    @ViewBuilder
    private func tagItems(_ sample: HealthMetricSample) -> some View {
        if sample.isDerived {
            HealthTag(title: "Derived", tone: .info)
        }
        if sample.isPartial {
            HealthTag(title: "Partial", tone: .warning)
        }
    }

    private func accessibilityLabel(
        for sample: HealthMetricSample,
        moment: String,
        valueText: String
    ) -> String {
        var parts = [moment, valueText]
        if sample.isDerived { parts.append("derived measurement") }
        if sample.isPartial { parts.append("partial reading") }
        if let source = sample.sourceLabel, !source.isEmpty { parts.append("source \(source)") }
        if let workout = sample.relatedWorkoutTitle, !workout.isEmpty {
            parts.append("workout \(workout)")
        }
        if let method = sample.method, !method.isEmpty { parts.append("method \(method)") }
        if let note = sample.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: ", ")
    }
}

struct HealthSleepNightList: View {
    let nights: [HealthSleepNight]
    let timeZone: TimeZone

    private var sortedNights: [HealthSleepNight] {
        nights.sorted { $0.dateString > $1.dateString }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Sleep nights")
            if sortedNights.isEmpty {
                Text("No sleep nights in this range")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.listRowMinHeight, alignment: .leading)
                    .stereoListGroup()
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(sortedNights.enumerated()), id: \.offset) { index, night in
                        if index > 0 { Divider().background(Theme.divider) }
                        nightRow(night)
                    }
                }
                .stereoListGroup()
            }
        }
    }

    private func nightRow(_ night: HealthSleepNight) -> some View {
        let date = HealthHistoryDates.parseDay(night.dateString, timeZone: timeZone) ?? night.date
        let dateText = HealthMetricFormat.sampleDate(date, timeZone: timeZone)
        let duration = night.totalSleepMinutes > 0
            ? HealthMetricFormat.sleepDuration(minutes: night.totalSleepMinutes)
            : "Unavailable"

        return VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                Text(duration)
                    .font(Theme.Font.headline)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: Theme.Spacing.space2)
                Text(dateText)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            if night.hasStageBreakdown {
                Text(stageLine(night))
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Stage breakdown unavailable")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            if night.sleepEfficiency > 0 {
                Text("Efficiency \(HealthMetricFormat.numeric(night.sleepEfficiency, precision: 0))%")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            if !night.isComplete || night.sourceLabel != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Spacing.space1) { statusItems(night) }
                    VStack(alignment: .leading, spacing: Theme.Spacing.space1) { statusItems(night) }
                }
            }
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(night, dateText: dateText, duration: duration))
    }

    @ViewBuilder
    private func statusItems(_ night: HealthSleepNight) -> some View {
        if !night.isComplete {
            HealthTag(title: "Incomplete", tone: .warning)
        }
        if let source = night.sourceLabel, !source.isEmpty {
            Text("Source: \(source)")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func stageLine(_ night: HealthSleepNight) -> String {
        let core = HealthMetricFormat.sleepDuration(minutes: night.coreMinutes)
        let deep = HealthMetricFormat.sleepDuration(minutes: night.deepMinutes)
        let rem = HealthMetricFormat.sleepDuration(minutes: night.remMinutes)
        return "Core \(core) · Deep \(deep) · REM \(rem)"
    }

    private func accessibilityLabel(
        _ night: HealthSleepNight,
        dateText: String,
        duration: String
    ) -> String {
        var parts = [dateText]
        if night.totalSleepMinutes > 0 {
            parts.append("Total sleep \(duration)")
        } else {
            parts.append("duration unavailable")
        }
        if night.hasStageBreakdown {
            parts.append("Core \(HealthMetricFormat.sleepDuration(minutes: night.coreMinutes))")
            parts.append("Deep \(HealthMetricFormat.sleepDuration(minutes: night.deepMinutes))")
            parts.append("REM \(HealthMetricFormat.sleepDuration(minutes: night.remMinutes))")
        } else {
            parts.append("stage breakdown unavailable")
        }
        if night.sleepEfficiency > 0 {
            parts.append("efficiency \(HealthMetricFormat.numeric(night.sleepEfficiency, precision: 0)) percent")
        }
        if !night.isComplete { parts.append("incomplete night") }
        if let source = night.sourceLabel, !source.isEmpty { parts.append("source \(source)") }
        return parts.joined(separator: ", ")
    }
}

struct HealthBodyCompositionBreakdownView: View {
    let composition: HealthBodyCompositionBreakdown
    let timeZone: TimeZone

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Body composition")
            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                Text("\(dateText) · \(composition.sourceLabel)")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                if let weight = composition.weightLbs {
                    valueRow("Weight", value: HealthMetricFormat.value(weight, unit: "lbs", precision: 1))
                }
                if let bodyFat = composition.bodyFatPercentage {
                    valueRow("Body fat", value: HealthMetricFormat.value(bodyFat, unit: "%", precision: 1))
                }
                if let leanMass = composition.leanMassKg {
                    leanMassRow(leanMass)
                }
                if let note = composition.note, !note.isEmpty {
                    Text(note)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.Spacing.space4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .stereoListGroup()
            .accessibilityElement(children: .combine)
        }
    }

    private var dateText: String {
        HealthMetricFormat.sampleDate(composition.date, timeZone: timeZone)
    }

    private func valueRow(_ title: String, value: String) -> some View {
        HealthDetailValueRow(title: title, value: value)
    }

    private func leanMassRow(_ value: Double) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            valueRow("Lean mass", value: HealthMetricFormat.value(value, unit: "kg", precision: 1))
            HealthTag(
                title: composition.isLeanMassDerived ? "Derived from paired weigh-in" : "Direct measurement",
                tone: composition.isLeanMassDerived ? .info : .neutral
            )
        }
    }
}

struct HealthMetricProvenanceSection: View {
    let provenance: HealthMetricProvenance
    let coverage: HealthMetricCoverage

    private var rows: [(label: String, value: String)] {
        var result: [(label: String, value: String)] = []
        let sources = provenance.sourceLabels.isEmpty
            ? "Source not recorded"
            : provenance.sourceLabels.joined(separator: ", ")
        result.append(("Sources", sources))
        if let method = provenance.method, !method.isEmpty {
            result.append(("Method", method))
        }
        if let derivation = provenance.derivation,
           !derivation.isEmpty,
           derivation != provenance.method {
            result.append(("Derivation", derivation))
        }
        result.append(("Coverage", HealthMetricFormat.coverage(coverage)))
        if let note = coverage.note, !note.isEmpty {
            result.append(("Coverage note", note))
        }
        result.append(("Sync", HealthMetricFormat.freshness(provenance.freshness)))
        if !provenance.freshness.sourceSummary.isEmpty {
            result.append(("Sync detail", provenance.freshness.sourceSummary))
        }
        result.append(("Reporting time zone", provenance.freshness.reportingTimeZoneIdentifier))
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Source & sync")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider().background(Theme.divider) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.label)
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.textTertiary)
                        Text(row.value)
                            .font(Theme.Font.subheadline)
                            .foregroundStyle(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
            .stereoListGroup()
        }
    }
}
