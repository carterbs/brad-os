import SwiftUI
import BradOSCore

enum VacationBadgeTone {
    case neutral
    case info
    case warning
    case success

    var foreground: Color {
        switch self {
        case .neutral: return Theme.neutral
        case .info: return Theme.info
        case .warning: return Theme.warning
        case .success: return Theme.success
        }
    }

    var fill: Color {
        switch self {
        case .neutral: return Theme.neutralFill
        case .info: return Theme.infoFill
        case .warning: return Theme.warningFill
        case .success: return Theme.successFill
        }
    }
}

struct VacationStatusBadge: View {
    let text: String
    let systemImage: String
    var tone: VacationBadgeTone = .neutral

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(Theme.Font.badge)
            .foregroundStyle(tone.foreground)
            .padding(.horizontal, Theme.Spacing.space2)
            .padding(.vertical, Theme.Spacing.space1)
            .frame(minHeight: 24)
            .background(tone.fill)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct VacationBannerView: View {
    let title: String
    let dateRange: String
    var progress: String?
    var detail: String?
    var returnText: String?
    var statusText: String?
    var isStale = false
    var isUnavailable = false
    var onEdit: (() -> Void)?
    var editLabel = "Edit"
    var editAccessibilityLabel: String?
    var accessibilityIdentifier = "vacation.banner"

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                Label(title, systemImage: statusIcon)
                    .font(Theme.Font.section)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: Theme.Spacing.space2)

                if let onEdit {
                    Button(editLabel, action: onEdit)
                        .font(Theme.Font.button)
                        .foregroundStyle(Theme.interactivePrimary)
                        .frame(minWidth: Theme.Dimensions.tapMin, minHeight: Theme.Dimensions.tapMin)
                        .accessibilityLabel(editAccessibilityLabel ?? "Edit vacation")
                        .accessibilityIdentifier("vacation.edit")
                }
            }

            Text(dateRange)
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if let progress {
                Text(progress)
                    .font(Theme.Font.detail)
                    .foregroundStyle(Theme.textPrimary)
                    .monospacedDigit()
            }

            if let detail {
                Text(detail)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let returnText {
                Text(returnText)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let statusText {
                Label(
                    statusText,
                    systemImage: isUnavailable ? "exclamationmark.triangle" : "clock.arrow.circlepath"
                )
                .font(Theme.Font.caption)
                .foregroundStyle(isUnavailable ? Theme.warning : Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.space4)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.strokeSubtle, lineWidth: 1)
        )
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private var statusIcon: String {
        if isUnavailable { return "exclamationmark.triangle" }
        if isStale { return "clock.arrow.circlepath" }
        return "airplane"
    }
}

struct VacationScopeToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool
    let accessibilityIdentifier: String

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(Theme.interactivePrimary)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

struct VacationInfoRow: View {
    let title: String
    let value: String
    var detail: String?
    var systemImage: String?

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: Theme.Typography.listRowIcon, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: Theme.Dimensions.iconFrameSM)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                Text(value)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.Spacing.space1)
        .accessibilityElement(children: .combine)
    }
}

struct VacationNoticeView: View {
    let text: String
    var systemImage = "exclamationmark.triangle"
    var tone: VacationBadgeTone = .warning
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            Image(systemName: systemImage)
                .font(.system(size: Theme.Typography.listRowIcon, weight: .medium))
                .foregroundStyle(tone.foreground)
                .frame(width: Theme.Dimensions.iconFrameSM)
                .accessibilityHidden(true)

            Text(text)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.interactivePrimary)
                    .frame(minHeight: Theme.Dimensions.tapMin)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.space3)
        .background(tone.fill)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
    }
}

struct VacationCoverageBadge: View {
    enum Coverage: Equatable {
        case complete
        case partial
        case unknown

        var text: String {
            switch self {
            case .complete: return "Coverage complete"
            case .partial: return "Partial coverage"
            case .unknown: return "Coverage unknown"
            }
        }

        var systemImage: String {
            switch self {
            case .complete: return "checkmark.circle"
            case .partial: return "circle.lefthalf.filled"
            case .unknown: return "questionmark.circle"
            }
        }

        var tone: VacationBadgeTone {
            switch self {
            case .complete: return .success
            case .partial, .unknown: return .warning
            }
        }
    }

    let coverage: Coverage

    var body: some View {
        VacationStatusBadge(text: coverage.text, systemImage: coverage.systemImage, tone: coverage.tone)
    }
}

extension VacationCoverageBadge.Coverage {
    init(_ status: VacationCoverageStatus) {
        switch status {
        case .complete: self = .complete
        case .partial: self = .partial
        case .unknown: self = .unknown
        }
    }
}

struct VacationDatePickerRow: View {
    let title: String
    @Binding var selection: Date
    let accessibilityIdentifier: String

    var body: some View {
        DatePicker(title, selection: $selection, displayedComponents: .date)
            .font(Theme.Font.body)
            .foregroundStyle(Theme.textPrimary)
            .frame(minHeight: Theme.Dimensions.tapMin)
            .accessibilityIdentifier(accessibilityIdentifier)
    }
}

#Preview("Vacation banner") {
    VacationBannerView(
        title: "Vacation mode",
        dateRange: "Jan 16–24, 2027",
        progress: "Day 5 of 9",
        detail: "Training and meal planning paused",
        returnText: "Regular plans resume Mon, Jan 25.",
        onEdit: {}
    )
    .padding()
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
