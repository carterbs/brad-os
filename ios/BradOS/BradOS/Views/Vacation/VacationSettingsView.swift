import SwiftUI
import Foundation
import BradOSCore

struct VacationEditorRequest: Identifiable {
    let id = UUID()
    let mode: VacationEditorMode
}

struct VacationReviewRequest: Identifiable {
    let id = UUID()
    let change: VacationChangeRequest
    let title: String
    let detail: String
    let resumeToday: Bool
    let saveTitle: String
}

struct VacationSettingsView: View {
    let viewModel: VacationViewModel
    @State private var editorRequest: VacationEditorRequest?
    @State private var reviewRequest: VacationReviewRequest?
    @State private var showingEditor = false
    @State private var showingReview = false
    @State private var hasStartedLoad = false

    private var locale: Locale { .current }
    private var planningZone: String { viewModel.planningTimeZone.identifier }
    private var currentWindow: VacationWindow? {
        viewModel.state.activeWindow ?? viewModel.state.upcomingWindow
    }
    private var scheduledWindows: [VacationWindow] {
        (viewModel.snapshot?.windows ?? [])
            .filter { $0.lastAwayDate >= viewModel.planningDate }
            .sorted { $0.startDate == $1.startDate ? $0.id < $1.id : $0.startDate < $1.startDate }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.space6) {
                statusSection
                if !scheduledWindows.isEmpty {
                    scheduledWindowsSection
                }
                primaryActionSection
                planningZoneSection
                unchangedSection
            }
            .padding(Theme.Spacing.space5)
        }
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle("Vacation mode")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .refreshable { await viewModel.refresh() }
        .task {
            hasStartedLoad = true
            await viewModel.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: VacationCacheService.scopeDidChangeNotification)) { _ in
            viewModel.resetForScopeChange()
            Task { await viewModel.load() }
        }
        .navigationDestination(isPresented: $showingEditor) {
            if let editorRequest {
                VacationEditorView(viewModel: viewModel, request: editorRequest)
            }
        }
        .navigationDestination(isPresented: $showingReview) {
            if let reviewRequest {
                VacationReviewView(viewModel: viewModel, request: reviewRequest)
            }
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Current status")

            if viewModel.snapshot == nil && (viewModel.isLoading || !hasStartedLoad) {
                ProgressView("Loading vacation mode...")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
            } else if viewModel.isPolicyUnknown {
                VacationNoticeView(
                    text: "Vacation policy is unavailable. Connect to verify your saved dates.",
                    systemImage: "wifi.exclamationmark",
                    tone: .warning,
                    actionTitle: "Retry",
                    action: { Task { await viewModel.load(forceRefresh: true) } }
                )
            } else if let currentWindow {
                banner(for: currentWindow)
            } else if let returned = viewModel.state.returnedWindow {
                returnedBanner(for: returned)
            } else {
                offCard
            }

            if let error = viewModel.error, viewModel.snapshot != nil {
                VacationNoticeView(
                    text: error.localizedDescription,
                    systemImage: "exclamationmark.triangle",
                    tone: .warning,
                    actionTitle: "Refresh",
                    action: { Task { await viewModel.refresh() } }
                )
            }
        }
    }

    private func banner(for window: VacationWindow) -> some View {
        let range = window.dateRange(planningTimeZone: planningZone)
        let statusText = viewModel.isStale || viewModel.isShowingCachedSnapshot
            ? VacationCopy.staleStatus(
                verifiedAt: viewModel.snapshot?.verifiedAt ?? Date(),
                locale: locale
            )
            : nil
        return VacationBannerView(
            title: viewModel.state.isActive ? "Vacation mode" : "Vacation planned",
            dateRange: window.formattedRange(planningTimeZone: planningZone, locale: locale),
            progress: viewModel.state.isActive
                ? range?.dayProgress(planningDate: viewModel.planningDate)
                : nil,
            detail: window.scopeSummary(),
            returnText: window.returnSummary(planningTimeZone: planningZone, locale: locale),
            statusText: statusText,
            isStale: viewModel.isStale || viewModel.isShowingCachedSnapshot,
            onEdit: { openEditor(.edit(window: window, isActive: viewModel.state.isActive)) },
            accessibilityIdentifier: "vacation.statusBanner"
        )
    }

    private func returnedBanner(for window: VacationWindow) -> some View {
        VacationBannerView(
            title: "Vacation ended",
            dateRange: window.formattedRange(planningTimeZone: planningZone, locale: locale),
            detail: "Normal plans have resumed.",
            statusText: viewModel.isStale || viewModel.isShowingCachedSnapshot
                ? VacationCopy.staleStatus(
                    verifiedAt: viewModel.snapshot?.verifiedAt ?? Date(),
                    locale: locale
                )
                : nil,
            isStale: viewModel.isStale || viewModel.isShowingCachedSnapshot,
            accessibilityIdentifier: "vacation.endedBanner"
        )
    }

    private var offCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Label("Vacation mode is off", systemImage: "airplane")
                .font(Theme.Font.section)
                .foregroundStyle(Theme.textPrimary)

            Text("Set dates to pause scheduled training, meal planning, or both. Normal activity recording stays available.")
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.space4)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.strokeSubtle, lineWidth: 1)
        )
        .accessibilityIdentifier("vacation.offCard")
    }

    @ViewBuilder
    private var scheduledWindowsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Vacation dates")

            VStack(spacing: 0) {
                ForEach(Array(scheduledWindows.enumerated()), id: \.element.id) { index, window in
                    if index > 0 {
                        Divider().overlay(Theme.divider)
                    }
                    VacationWindowRow(
                        window: window,
                        isActive: window.contains(viewModel.planningDate),
                        planningTimeZone: planningZone,
                        locale: locale,
                        onEdit: { openEditor(.edit(window: window, isActive: window.contains(viewModel.planningDate))) },
                        onCancel: { openCancelReview(for: window) },
                        onEndEarly: { openEditor(.endEarly(window: window)) }
                    )
                }
            }
            .stereoListGroup()
        }
    }

    @ViewBuilder
    private var primaryActionSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            if viewModel.state.isOff || viewModel.state.phase == .returned {
                Button("Set vacation dates") { openEditor(.create) }
                    .buttonStyle(PrimaryButtonStyle())
                    .frame(maxWidth: .infinity)
                    .disabled(viewModel.isPolicyUnknown)
                    .accessibilityIdentifier("vacation.setDates")
            } else if !scheduledWindows.isEmpty {
                Button("Add another vacation") { openEditor(.create) }
                    .buttonStyle(SecondaryButtonStyle())
                    .frame(maxWidth: .infinity)
                    .disabled(viewModel.isPolicyUnknown)
                    .accessibilityIdentifier("vacation.addDates")
            }
        }
    }

    private var planningZoneSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Planning zone")
            VacationInfoRow(
                title: "Dates follow",
                value: "\(zoneName) (\(planningZone))",
                detail: "Vacation dates stay anchored to this home planning zone even when you travel.",
                systemImage: "globe"
            )
        }
    }

    private var unchangedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "What stays unchanged")
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                unchangedRow("Stored meal plans")
                unchangedRow("Progression targets")
                unchangedRow("Actual records and imports")
                unchangedRow("Existing streak credits")
                unchangedRow("Intervals.icu calendar")
            }
            .padding(Theme.Spacing.space4)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                    .stroke(Theme.strokeSubtle, lineWidth: 1)
            )
        }
    }

    private var zoneName: String {
        viewModel.planningTimeZone.localizedName(for: .standard, locale: locale)
            ?? viewModel.planningTimeZone.identifier
    }

    private func unchangedRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space2) {
            Image(systemName: "checkmark")
                .font(.system(size: Theme.Typography.iconSM, weight: .semibold))
                .foregroundStyle(Theme.success)
                .frame(width: Theme.Dimensions.iconFrameSM)
                .accessibilityHidden(true)
            Text(text)
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func openEditor(_ mode: VacationEditorMode) {
        editorRequest = VacationEditorRequest(mode: mode)
        showingEditor = true
    }

    private func openCancelReview(for window: VacationWindow) {
        reviewRequest = VacationReviewRequest(
            change: VacationChangeRequest(action: .cancel, windowId: window.id),
            title: "Cancel vacation",
            detail: "This removes the upcoming window. Stored plans and actual records are unchanged.",
            resumeToday: false,
            saveTitle: "Cancel vacation"
        )
        showingReview = true
    }
}

private struct VacationWindowRow: View {
    let window: VacationWindow
    let isActive: Bool
    let planningTimeZone: String
    let locale: Locale
    let onEdit: () -> Void
    let onCancel: () -> Void
    let onEndEarly: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                Text(window.formattedRange(planningTimeZone: planningTimeZone, locale: locale))
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Spacing.space2)
                VacationStatusBadge(
                    text: isActive ? "Active" : "Upcoming",
                    systemImage: isActive ? "pause.circle" : "calendar",
                    tone: isActive ? .info : .neutral
                )
            }

            Text(window.scopeSummary())
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Spacing.space2) { actions }
                VStack(alignment: .leading, spacing: Theme.Spacing.space2) { actions }
            }
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("vacation.window.\(window.id)")
    }

    @ViewBuilder
    private var actions: some View {
        Button("Edit", action: onEdit)
            .buttonStyle(SecondaryButtonStyle())
            .accessibilityIdentifier("vacation.edit.\(window.id)")
        if isActive {
            Button("End early", action: onEndEarly)
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityIdentifier("vacation.endEarly.\(window.id)")
        } else {
            Button("Cancel", action: onCancel)
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityIdentifier("vacation.cancel.\(window.id)")
        }
    }
}

#Preview("Settings") {
    NavigationStack {
        VacationSettingsView(viewModel: VacationViewModel(apiClient: MockAPIClient()))
    }
    .preferredColorScheme(.light)
}
