import SwiftUI
import BradOSCore

/// A badge displaying workout status with appropriate color
struct StatusBadge: View {
    let status: WorkoutStatus

    var body: some View {
        Text(status.rawValue.capitalized.replacingOccurrences(of: "_", with: " "))
            .font(Theme.Font.badge)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(minHeight: 24)
            .background(statusFill)
            .foregroundColor(statusColor)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }

    private var statusColor: Color {
        switch status {
        case .pending:
            return Theme.info
        case .inProgress:
            return Theme.warning
        case .completed:
            return Theme.success
        case .skipped:
            return Theme.neutral
        }
    }

    private var statusFill: Color {
        switch status {
        case .pending:
            return Theme.infoFill
        case .inProgress:
            return Theme.warningFill
        case .completed:
            return Theme.successFill
        case .skipped:
            return Theme.neutralFill
        }
    }
}

/// Generic status badge for any text and color
struct GenericBadge: View {
    let text: String
    let color: Color
    let fill: Color

    var body: some View {
        Text(text)
            .font(Theme.Font.badge)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(minHeight: 24)
            .background(fill)
            .foregroundColor(color)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }
}

#Preview {
    VStack(spacing: Theme.Spacing.space4) {
        StatusBadge(status: .pending)
        StatusBadge(status: .inProgress)
        StatusBadge(status: .completed)
        StatusBadge(status: .skipped)

        GenericBadge(text: "Week 2", color: Theme.interactivePrimary, fill: Theme.infoFill)
        GenericBadge(text: "Deload", color: Theme.warning, fill: Theme.warningFill)
    }
    .padding()
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
