import SwiftUI
import BradOSCore

/// Generalized metric detail screen that inherits the explorer's selected range.
struct HealthMetricDetailView: View {
    @Environment(\.isTabActive) private var isTabActive
    @Environment(\.scenePhase) private var scenePhase
    let model: HealthExplorerModel
    let metric: HealthMetricID

    private var detail: HealthMetricDetail? {
        model.detail(for: metric)
    }

    private var isActive: Bool {
        isTabActive && scenePhase == .active
    }

    private var taskID: LoadKey {
        LoadKey(metric: metric, range: model.selectedRange, active: isActive, revision: model.sourceRevision)
    }

    private struct LoadKey: Hashable {
        let metric: HealthMetricID
        let range: HealthTimeRange
        let active: Bool
        let revision: Int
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
                .refreshable {
                    guard isActive else { return }
                    await model.refresh()
                }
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
            guard !Task.isCancelled else { return }
            guard isActive else {
                model.cancelLoad()
                return
            }
            await model.loadMetricDetail(for: metric)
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
            Button("Try again", action: retry)
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityIdentifier("health.metricDetail.retry")
        }
        .padding(Theme.Spacing.space6)
        .accessibilityIdentifier("health.metricDetail.unavailable")
    }

    private func retry() {
        guard isActive else { return }
        model.invalidateSources(accessChanged: false)
    }
}
