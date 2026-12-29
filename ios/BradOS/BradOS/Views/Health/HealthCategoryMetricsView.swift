import SwiftUI
import BradOSCore

/// Renders the selected category's metric content. Overview and Training are
/// owned by the Health shell, while this view owns Recovery, Body and Cardio.
struct HealthCategoryMetricsView: View {
    let model: HealthExplorerModel

    var body: some View {
        switch model.selectedCategory {
        case .recovery:
            HealthRecoveryView(model: model)
        case .body:
            HealthBodyView(model: model)
        case .cardio:
            HealthCardioView(model: model)
        case .overview, .training:
            EmptyView()
        }
    }
}

struct HealthRecoveryView: View {
    let model: HealthExplorerModel

    var body: some View {
        if let data = model.recoveryData {
            HealthRecoveryContent(model: model, data: data)
        } else {
            HealthCategoryStatePlaceholder(
                category: .recovery,
                isLoading: model.isLoading || model.state == .idle || model.state == .loading,
                errorMessage: model.errorMessage,
                onRetry: { Task { await model.load() } }
            )
        }
    }
}

struct HealthBodyView: View {
    let model: HealthExplorerModel

    var body: some View {
        if let data = model.bodyData {
            HealthBodyContent(model: model, data: data)
        } else {
            HealthCategoryStatePlaceholder(
                category: .body,
                isLoading: model.isLoading || model.state == .idle || model.state == .loading,
                errorMessage: model.errorMessage,
                onRetry: { Task { await model.load() } }
            )
        }
    }
}

struct HealthCardioView: View {
    let model: HealthExplorerModel

    var body: some View {
        if let data = model.cardioData {
            HealthCardioContent(model: model, data: data)
        } else {
            HealthCategoryStatePlaceholder(
                category: .cardio,
                isLoading: model.isLoading || model.state == .idle || model.state == .loading,
                errorMessage: model.errorMessage,
                onRetry: { Task { await model.load() } }
            )
        }
    }
}

private struct HealthCategoryStatePlaceholder: View {
    let category: HealthCategory
    let isLoading: Bool
    let errorMessage: String?
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.space4) {
            if isLoading {
                ProgressView().tint(Theme.textSecondary)
                Text("Loading \(category.title.lowercased())…")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: Theme.Typography.iconMD, weight: .medium))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                Text(errorMessage ?? "\(category.title) data is not available yet.")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again", action: onRetry)
                    .buttonStyle(SecondaryButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.space8)
        .accessibilityIdentifier("health.category.state.\(category.rawValue)")
    }
}
