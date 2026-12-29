import SwiftUI
import BradOSCore

struct HealthPinEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var state: HealthPinEditorState
    private let onChange: ([HealthMetricID]) -> Void

    init(pins: [HealthMetricID], onChange: @escaping ([HealthMetricID]) -> Void) {
        _state = State(initialValue: HealthPinEditorState(pins: pins))
        self.onChange = onChange
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Spacing.space6) {
                    pinnedSection
                    availableSection
                    resetSection
                }
                .padding(Theme.Spacing.space5)
            }
            .background(AppBackground().ignoresSafeArea())
            .navigationTitle("Edit Pins")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .foregroundColor(Theme.interactivePrimary)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var pinnedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Pinned")
            Text("Shown on the Health overview. Reorder or remove metrics here.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
            if state.pins.isEmpty {
                Text("No pinned metrics. Add metrics below.")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .stereoListGroup()
            } else {
                VStack(spacing: 0) {
                    ForEach(state.pins) { metric in
                        if let first = state.pins.first, metric != first {
                            Divider().background(Theme.divider)
                        }
                        HealthPinnedMetricRow(
                            metric: metric,
                            canMoveUp: state.canMoveUp(metric),
                            canMoveDown: state.canMoveDown(metric),
                            isAccessibilityLayout: dynamicTypeSize.isAccessibilitySize,
                            onMoveUp: { update { $0.moveUp(metric) } },
                            onMoveDown: { update { $0.moveDown(metric) } },
                            onRemove: { update { $0.remove(metric) } }
                        )
                    }
                }
                .stereoListGroup()
            }
        }
    }

    private var availableSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Available")
            if state.unpinnedMetrics.isEmpty {
                Text("All supported metrics are pinned.")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .stereoListGroup()
            } else {
                VStack(spacing: 0) {
                    ForEach(state.unpinnedMetrics) { metric in
                        if let first = state.unpinnedMetrics.first, metric != first {
                            Divider().background(Theme.divider)
                        }
                        Button {
                            update { $0.add(metric) }
                        } label: {
                            HealthAvailableMetricRow(metric: metric)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("health.pin.add.\(metric.rawValue)")
                    }
                }
                .stereoListGroup()
            }
        }
    }

    private var resetSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Button("Reset to defaults") {
                update { $0.setPins(HealthPinStore.defaultPins) }
            }
            .buttonStyle(SecondaryButtonStyle())
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("health.pin.reset")
            Text("Pins are stored on this installation and API environment only. They do not change Apple Health access.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
        }
    }

    private func update(_ mutation: (inout HealthPinEditorState) -> Void) {
        mutation(&state)
        onChange(state.pins)
    }
}

private struct HealthPinnedMetricRow: View {
    let metric: HealthMetricID
    let canMoveUp: Bool
    let canMoveDown: Bool
    let isAccessibilityLayout: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onRemove: () -> Void

    var body: some View {
        let layout = isAccessibilityLayout
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.space2))
            : AnyLayout(HStackLayout(spacing: Theme.Spacing.space2))
        return layout {
            metricLabel
                .frame(maxWidth: .infinity, alignment: .leading)
            controls
        }
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.vertical, Theme.Spacing.space2)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("health.pin.row.\(metric.rawValue)")
    }

    private var metricLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(metric.title)
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)
            Text(metric.unit)
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button(action: onMoveUp) {
                Image(systemName: "chevron.up")
                    .frame(width: Theme.Dimensions.tapMin, height: Theme.Dimensions.tapMin)
            }
            .disabled(!canMoveUp)
            .foregroundColor(canMoveUp ? Theme.interactivePrimary : Theme.textDisabled)
            .buttonStyle(.plain)
            .accessibilityLabel("Move \(metric.title) up")
            .accessibilityIdentifier("health.pin.up.\(metric.rawValue)")

            Button(action: onMoveDown) {
                Image(systemName: "chevron.down")
                    .frame(width: Theme.Dimensions.tapMin, height: Theme.Dimensions.tapMin)
            }
            .disabled(!canMoveDown)
            .foregroundColor(canMoveDown ? Theme.interactivePrimary : Theme.textDisabled)
            .buttonStyle(.plain)
            .accessibilityLabel("Move \(metric.title) down")
            .accessibilityIdentifier("health.pin.down.\(metric.rawValue)")

            Button(role: .destructive, action: onRemove) {
                Image(systemName: "minus.circle")
                    .frame(width: Theme.Dimensions.tapMin, height: Theme.Dimensions.tapMin)
            }
            .foregroundColor(Theme.destructive)
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(metric.title) pin")
            .accessibilityIdentifier("health.pin.remove.\(metric.rawValue)")
        }
        .font(.system(size: Theme.Typography.iconSM, weight: .semibold))
    }
}

private struct HealthAvailableMetricRow: View {
    let metric: HealthMetricID

    var body: some View {
        HStack(spacing: Theme.Spacing.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(metric.title)
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
                Text(metric.unit)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
            }
            Spacer(minLength: Theme.Spacing.space2)
            Image(systemName: "plus.circle.fill")
                .font(.system(size: Theme.Typography.iconMD, weight: .semibold))
                .foregroundColor(Theme.interactivePrimary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.vertical, Theme.Spacing.space2)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Pin \(metric.title), \(metric.unit)")
        .accessibilityAddTraits(.isButton)
    }
}

#Preview {
    HealthPinEditorView(pins: [.weight, .sleep, .hrv, .restingHeartRate]) { _ in }
        .preferredColorScheme(.light)
}
