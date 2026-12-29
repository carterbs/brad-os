import SwiftUI
import BradOSCore

/// Generalized metric detail screen that inherits the explorer's selected range.
struct HealthMetricDetailView: View {
    let model: HealthExplorerModel
    let metric: HealthMetricID

    private var detail: HealthMetricDetail? {
        model.detail(for: metric)
    }

    private var taskID: String {
        "\(metric.rawValue)|\(model.selectedRange.rawValue)|\(model.window.current.startDay)"
    }

    var body: some View {
        Group {
            if let detail {
                ScrollView {
                    HealthMetricDetailContent(
                        detail: detail,
                        window: model.window,
                        onRetry: retry
                    )
                    .padding(Theme.Spacing.space5)
                }
                .refreshable { await model.refresh() }
            } else if model.isLoading || model.state == .idle || model.state == .loading {
                loadingState
            } else {
                unavailableState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle(metric.title)
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task(id: taskID) {
            await loadDetailIfNeeded()
        }
    }

    private var loadingState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            ProgressView().tint(Theme.textSecondary)
            Text("Loading \(metric.title.lowercased())…")
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(Theme.Spacing.space5)
        .accessibilityIdentifier("health.metricDetail.loading")
    }

    private var unavailableState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            Text(metric.title)
                .font(Theme.Font.section)
                .foregroundStyle(Theme.textPrimary)
            Text(model.errorMessage ?? "No readings are available for this metric.")
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try again") {
                Task { await model.loadMetricDetail(for: metric) }
            }
            .buttonStyle(SecondaryButtonStyle())
            .accessibilityIdentifier("health.metricDetail.retry")
        }
        .padding(Theme.Spacing.space6)
        .accessibilityIdentifier("health.metricDetail.unavailable")
    }

    private func retry() {
        Task { await model.refresh() }
    }

    @MainActor
    private func loadDetailIfNeeded() async {
        if model.detail(for: metric) == nil {
            await model.loadMetricDetail(for: metric)
        }
    }
}
