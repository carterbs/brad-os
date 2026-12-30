import SwiftUI
import BradOSCore

/// Compact two-line setup preview shown above the set table in a workout card.
struct WorkoutEquipmentSetupPreview: View {
    let presentation: EquipmentSetupPresentation
    let onTap: () -> Void

    private var lines: [String] {
        Array(presentation.setup.previewLines.prefix(2))
    }

    private var accessibilityValue: String {
        var parts = [presentation.setup.accessibilitySummary]
        if presentation.isStale {
            parts.append("Saved setup")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: ". ")
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: Theme.Typography.iconSM, weight: .semibold))
                    .foregroundColor(Theme.interactivePrimary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(Theme.Font.detail)
                            .foregroundColor(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if presentation.isStale {
                        Text(staleText)
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.system(.caption2).weight(.semibold))
                    .foregroundColor(Theme.textSecondary)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(minHeight: Theme.Dimensions.tapMin, alignment: .leading)
        .stereoPanel(padding: Theme.Spacing.space3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Equipment setup")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Opens equipment setup details and editing.")
        .accessibilityIdentifier("equipment-setup-preview")
    }

    private var staleText: String {
        "Saved setup · \(presentation.verificationDate.formatted(date: .abbreviated, time: .shortened))"
    }
}

/// Full setup details used in the exercise detail screen.
struct EquipmentSetupSummaryView: View {
    let setup: EquipmentSetup

    private var label: String? {
        guard let equipmentLabel = setup.equipmentLabel else { return nil }
        let trimmed = equipmentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var visibleCues: [EquipmentSetupCue] {
        setup.cues.filter { cue in
            !cue.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !cue.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            if let label {
                Text(label)
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
            }

            ForEach(visibleCues) { cue in
                VStack(alignment: .leading, spacing: 2) {
                    Text(cue.label)
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                    Text(cue.value)
                        .font(Theme.Font.detail)
                        .foregroundColor(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }

            Text("Updated \(setup.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection(padding: Theme.Spacing.space4)
    }
}
