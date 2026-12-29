import SwiftUI

/// Existing activity contexts reachable from the Health Start action.
enum HealthStartActivity: String, CaseIterable, Identifiable {
    case lifting
    case stretching
    case meditation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lifting: return "Lifting"
        case .stretching: return "Stretching"
        case .meditation: return "Meditation"
        }
    }

    var subtitle: String {
        switch self {
        case .lifting: return "Open workouts, programs, and exercises"
        case .stretching: return "Start a guided mobility session"
        case .meditation: return "Choose a guided mindfulness session"
        }
    }

    var iconName: String {
        switch self {
        case .lifting: return "dumbbell.fill"
        case .stretching: return "figure.flexibility"
        case .meditation: return "brain.head.profile"
        }
    }

    var tint: Color {
        switch self {
        case .lifting: return Theme.lifting
        case .stretching: return Theme.stretch
        case .meditation: return Theme.meditation
        }
    }

    var accessibilityIdentifier: String {
        "health.start.\(rawValue)"
    }

    @MainActor
    func open(in appState: AppState) {
        switch self {
        case .lifting:
            appState.isShowingLiftingContext = true
        case .stretching:
            appState.isShowingStretch = true
        case .meditation:
            appState.isShowingMeditation = true
        }
    }
}

/// Compact launcher for the existing lifting, stretching, and meditation flows.
struct HealthStartSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Spacing.space3) {
                    ForEach(HealthStartActivity.allCases) { activity in
                        Button {
                            dismiss()
                            activity.open(in: appState)
                        } label: {
                            HealthStartRow(activity: activity)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(activity.accessibilityIdentifier)
                    }
                }
                .padding(Theme.Spacing.space5)
            }
            .background(AppBackground().ignoresSafeArea())
            .navigationTitle("Start")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .foregroundColor(Theme.interactivePrimary)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct HealthStartRow: View {
    let activity: HealthStartActivity

    var body: some View {
        HStack(spacing: Theme.Spacing.space3) {
            Image(systemName: activity.iconName)
                .font(.system(size: Theme.Typography.iconMD, weight: .semibold))
                .foregroundColor(activity.tint)
                .frame(width: 44, height: 44)
                .background(Theme.Background.deep)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(activity.title)
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
                Text(activity.subtitle)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)

            Spacer(minLength: Theme.Spacing.space2)

            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(activity.title). \(activity.subtitle)")
        .accessibilityAddTraits(.isButton)
    }
}

#Preview {
    HealthStartSheet()
        .environmentObject(AppState())
        .preferredColorScheme(.light)
}
