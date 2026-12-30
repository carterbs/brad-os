import SwiftUI
import BradOSCore

enum HealthShellRoute: String, Hashable {
    case trainingCalendar
    case healthSync
    case activityHistory
}

/// Chart-led Health tab with shared category and time-range navigation.
struct HealthView: View {
    @Environment(\.isTabActive) private var isTabActive
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: HealthExplorerModel
    @State var healthHistoryViewModel: HealthHistoryViewModel
    @State var selectedWeekStart = Date()
    @State private var hasMountedExplorer = false
    @State private var showingStartSheet = false
    @State private var showingPinEditor = false
    @State private var route: HealthShellRoute?

    init(apiClient: APIClientProtocol? = nil, model: HealthExplorerModel? = nil) {
        let client = apiClient ?? DefaultAPIClient.instance
        let historyClient = (client as? any HealthHistoryAPIProviding) ?? MockAPIClient()
        let resolved = model ?? HealthExplorerModel(apiClient: client)
        _model = State(initialValue: resolved)
        _healthHistoryViewModel = State(initialValue: HealthHistoryViewModel(apiClient: historyClient))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Spacing.space3) {
                    if hasMountedExplorer {
                        controlsSection
                        if let message = inlineErrorMessage {
                            inlineErrorBanner(message)
                        }
                        categoryContent
                    } else {
                        HealthExplorerPlaceholder()
                    }
                }
                .padding(.horizontal, Theme.Spacing.space5)
                .padding(.top, Theme.Spacing.space1)
                .padding(.bottom, Theme.Spacing.space6)
            }
            .background(AppBackground().ignoresSafeArea())
            .navigationTitle("Health")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingStartSheet = true
                    } label: {
                        HStack(spacing: Theme.Spacing.space1) {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Start")
                                .font(Theme.Font.button)
                        }
                    }
                    .foregroundColor(Theme.interactivePrimary)
                    .accessibilityLabel("Start activity")
                    .accessibilityHint("Opens lifting, stretching, and meditation")
                    .accessibilityIdentifier("health.start")
                }
            }
            .sheet(isPresented: $showingStartSheet) {
                HealthStartSheet()
            }
            .sheet(isPresented: $showingPinEditor) {
                pinEditorSheet
            }
            .navigationDestination(item: $route) { destination in
                switch destination {
                case .trainingCalendar:
                    TrainingConsistencyView()
                case .healthSync:
                    HealthSyncView()
                case .activityHistory:
                    HistoryView()
                }
            }
            .task(id: loadKey) {
                guard !Task.isCancelled else { return }
                guard isActive else {
                    model.cancelLoad()
                    return
                }
                if !hasMountedExplorer {
                    // Show navigation and the Start button before mounting the filter
                    // scrollers. A yield can still run within the same SwiftUI update.
                    await HealthFirstFrame().wait()
                    guard !Task.isCancelled else { return }
                    hasMountedExplorer = true
                }
                await model.load()
            }
            .refreshable {
                guard isActive else { return }
                await model.refresh()
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .modifier(TabUXDestinationView(tab: "Health"))
        #endif
        .onDisappear { model.cancelLoad() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            model.invalidateSources(accessChanged: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            model.invalidateSources(accessChanged: false)
        }
    }

    private var controlsSection: some View {
        VStack(spacing: Theme.Spacing.space2) {
            HealthCategoryPicker(selection: categoryBinding)
            HealthRangePicker(selection: rangeBinding)
            HealthRangeBoundsLabel(window: model.window)
        }
    }

    private var categoryBinding: Binding<HealthCategory> {
        Binding(
            get: { model.selectedCategory },
            set: { newValue in model.selectedCategory = newValue }
        )
    }

    private var rangeBinding: Binding<HealthTimeRange> {
        Binding(
            get: { model.selectedRange },
            set: { newValue in model.selectedRange = newValue }
        )
    }

    @ViewBuilder
    private var categoryContent: some View {
        switch model.selectedCategory {
        case .overview:
            overviewContent
        case .training:
            trainingContent
        case .recovery, .body, .cardio:
            HealthCategoryMetricsView(model: model)
        }
    }

    private var overviewContent: some View {
        HealthOverviewView(
            model: model,
            onEditPins: { showingPinEditor = true },
            onSelectTraining: { model.selectedCategory = .training },
            onOpenHistory: { route = .activityHistory },
            onOpenSource: { route = .healthSync },
            onRetry: retry
        )
    }

    @ViewBuilder
    private var trainingContent: some View {
        if let data = model.trainingData {
            HealthTrainingCategoryView(
                data: data,
                onRetry: retry,
                onOpenCalendar: { route = .trainingCalendar },
                onOpenHistory: { route = .activityHistory },
                onOpenSource: { route = .healthSync }
            )
        } else if model.isLoading || model.state == .loading || model.state == .idle {
            LoadingView(message: "Loading training…")
                .frame(minHeight: 260)
        } else if case .failed(let message) = model.state {
            ErrorStateView(message: message, retryAction: retry)
        } else {
            EmptyStateView(
                iconName: "calendar",
                title: "No training data",
                message: model.errorMessage ?? "No training data is available for this range.",
                buttonTitle: "Try Again",
                buttonAction: retry
            )
        }
    }

    private var pinEditorSheet: some View {
        HealthPinEditorView(pins: model.pins) { updatedPins in
            if updatedPins != model.pins { model.setPins(updatedPins) }
        }
    }

    private var isActive: Bool {
        isTabActive && scenePhase == .active && route == nil
    }

    private var loadKey: HealthLoadKey {
        HealthLoadKey(
            active: isActive,
            category: model.selectedCategory,
            range: model.selectedRange,
            pins: model.pins,
            revision: model.sourceRevision
        )
    }

    private var inlineErrorMessage: String? {
        guard !model.isLoading, case .failed(let message) = model.state, hasDisplayedContent else {
            return nil
        }
        if model.selectedCategory == .overview, case .failed = model.overviewData?.state {
            return nil
        }
        return message
    }

    private var hasDisplayedContent: Bool {
        switch model.selectedCategory {
        case .overview:
            return model.overviewData != nil
        case .training:
            guard let data = model.trainingData else { return false }
            return data.summary != nil
                || !data.entries.isEmpty
                || !data.confirmedActivities.isEmpty
                || !data.uncertainActivities.isEmpty
        case .recovery:
            return model.recoveryData != nil
        case .body:
            return model.bodyData != nil
        case .cardio:
            return model.cardioData != nil
        }
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space2) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: Theme.Typography.iconSM, weight: .semibold))
                .foregroundColor(Theme.destructive)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Could not refresh health data")
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
                Text(message)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.space2)
            Button("Retry", action: retry)
                .font(Theme.Font.button)
                .foregroundColor(Theme.interactivePrimary)
                .frame(minHeight: Theme.Dimensions.tapMin)
                .buttonStyle(.plain)
                .accessibilityIdentifier("health.retry")
        }
        .padding(Theme.Spacing.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
        .accessibilityIdentifier("health.inlineError")
    }

    var rowDivider: some View {
        Divider()
            .overlay(Theme.divider)
            .padding(.leading, Theme.Spacing.space4 + 36 + Theme.Spacing.space3)
    }

    private func retry() {
        guard isActive else { return }
        model.invalidateSources(accessChanged: false)
    }
}

private struct HealthLoadKey: Hashable {
    let active: Bool
    let category: HealthCategory
    let range: HealthTimeRange
    let pins: [HealthMetricID]
    let revision: Int
}

struct RecentActivityRowPlaceholder: View {
    var body: some View {
        HStack(spacing: Theme.Spacing.space4) {
            RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                .fill(Theme.Background.deep)
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                    .fill(Theme.Background.deep)
                    .frame(width: 100, height: 14)
                RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                    .fill(Theme.Background.surface)
                    .frame(width: 60, height: 12)
            }
            Spacer()
            RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                .fill(Theme.Background.deep)
                .frame(width: 50, height: 12)
                .accessibilityHidden(true)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .accessibilityHidden(true)
    }
}

#Preview("Health Overview") {
    HealthView(apiClient: MockAPIClient())
        .environmentObject(AppState())
        .preferredColorScheme(.light)
        .background(AppBackground().ignoresSafeArea())
}

private struct HealthExplorerPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            ForEach(0..<2) { _ in
                Capsule()
                    .fill(Theme.neutralFill)
                    .frame(height: Theme.Dimensions.tapMin)
            }
            Text("Loading health overview…")
                .font(Theme.Font.caption)
                .redacted(reason: .placeholder)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading health overview")
    }
}

/// A one-shot display callback. Releasing the tab must not leave a display link running.
@MainActor
private final class HealthFirstFrame: NSObject {
    private var link: CADisplayLink?
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                let link = CADisplayLink(target: self, selector: #selector(finish))
                self.link = link
                link.add(to: .main, forMode: .common)
            }
        } onCancel: {
            Task { @MainActor in self.finish() }
        }
    }

    @objc private func finish() {
        link?.invalidate()
        link = nil
        continuation?.resume()
        continuation = nil
    }
}
