import SwiftUI
import Foundation
import BradOSCore

struct VacationEditorView: View {
    let viewModel: VacationViewModel
    let request: VacationEditorRequest

    @Environment(\.dismiss) private var dismiss
    @State private var startDate: Date
    @State private var lastAwayDate: Date
    @State private var trainingScope: Bool
    @State private var mealsScope: Bool
    @State private var resumeToday: Bool
    @State private var reviewRequest: VacationReviewRequest?
    @State private var showingReview = false

    private var locale: Locale { .current }
    private var planningZone: String { viewModel.planningTimeZone.identifier }
    private var planningCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = viewModel.planningTimeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    init(viewModel: VacationViewModel, request: VacationEditorRequest) {
        self.viewModel = viewModel
        self.request = request
        let zone = viewModel.planningTimeZone
        let initial = VacationEditorDraft(mode: request.mode, planningDate: viewModel.planningDate)
        _startDate = State(initialValue: Self.date(from: initial.startDate, in: zone))
        _lastAwayDate = State(initialValue: Self.date(from: initial.lastAwayDate, in: zone))
        _trainingScope = State(initialValue: initial.trainingScope)
        _mealsScope = State(initialValue: initial.mealsScope)
        _resumeToday = State(initialValue: false)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.space6) {
                dateSection
                scopeSection
                summarySection
                if let validationMessage {
                    VacationNoticeView(text: validationMessage, tone: .warning)
                }
                reviewButton
            }
            .padding(Theme.Spacing.space5)
        }
        .background(AppBackground().ignoresSafeArea())
        .environment(\.calendar, planningCalendar)
        .environment(\.timeZone, viewModel.planningTimeZone)
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationDestination(isPresented: $showingReview) {
            if let reviewRequest {
                VacationReviewView(viewModel: viewModel, request: reviewRequest) {
                    showingReview = false
                    Task { @MainActor in
                        await Task.yield()
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var dateSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Away dates")

            if isEndEarly {
                VacationInfoRow(
                    title: "Current away dates",
                    value: "\(formatted(civilStart)) – \(formatted(civilLast))",
                    detail: "Today is \(formatted(viewModel.planningDate)).",
                    systemImage: "calendar"
                )
                endEarlyPicker
            } else {
                VStack(spacing: Theme.Spacing.space3) {
                    if isEditingActive {
                        VacationInfoRow(
                            title: "First day away",
                            value: formatted(civilStart),
                            detail: "The start date can’t change after vacation begins.",
                            systemImage: "calendar"
                        )
                    } else {
                        VacationDatePickerRow(
                            title: "First day away",
                            selection: $startDate,
                            accessibilityIdentifier: "vacation.startDate"
                        )
                    }
                    Divider().overlay(Theme.divider)
                    VacationDatePickerRow(
                        title: "Last day away",
                        selection: $lastAwayDate,
                        accessibilityIdentifier: "vacation.lastAwayDate"
                    )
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
    }

    @ViewBuilder
    private var scopeSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "What should pause")

            if isEndEarly {
                VacationInfoRow(
                    title: "Paused scopes",
                    value: currentWindow?.scopeSummary() ?? "No scopes selected",
                    detail: "Ending early keeps earlier away history and resumes the selected workflows.",
                    systemImage: "pause.circle"
                )
            } else {
                VStack(spacing: Theme.Spacing.space4) {
                    VacationScopeToggleRow(
                        title: VacationScope.training.displayName,
                        subtitle: VacationScope.training.pausedDescription,
                        isOn: $trainingScope,
                        accessibilityIdentifier: "vacation.scope.training"
                    )
                    Divider().overlay(Theme.divider)
                    VacationScopeToggleRow(
                        title: VacationScope.meals.displayName,
                        subtitle: VacationScope.meals.pausedDescription,
                        isOn: $mealsScope,
                        accessibilityIdentifier: "vacation.scope.meals"
                    )
                }
                .padding(Theme.Spacing.space4)
                .background(Theme.Background.surface)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                        .stroke(Theme.strokeSubtle, lineWidth: 1)
                )
            }

            if isEditingActive, scopesChanged {
                VacationNoticeView(
                    text: "Scope changes apply tomorrow, \(formatted(tomorrow)). Earlier away days keep their existing scopes.",
                    systemImage: "calendar.badge.clock",
                    tone: .info
                )
            } else if isEditingActive, lastAwayChanged {
                VacationNoticeView(
                    text: "Date changes apply starting tomorrow, \(formatted(tomorrow)). Earlier away days stay as saved.",
                    systemImage: "calendar.badge.clock",
                    tone: .info
                )
            }
        }
    }

    @ViewBuilder
    private var summarySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Return and end behavior")

            if isEndEarly {
                endEarlySummary
            } else if let range = VacationDateRange(
                startDate: civilStart,
                lastAwayDate: civilLast,
                planningTimeZone: planningZone
            ) {
                dateRangeSummary(range)
            }
        }
    }

    private var endEarlySummary: some View {
        summaryCard {
            VacationInfoRow(
                title: "Resume",
                value: resumeToday
                    ? "Today, \(formatted(viewModel.planningDate))"
                    : "Tomorrow, \(formatted(tomorrow))",
                detail: "Earlier away days stay paused and unchanged.",
                systemImage: "arrow.uturn.forward"
            )
            planningZoneRow
            endBehaviorRow
        }
    }

    private func dateRangeSummary(_ range: VacationDateRange) -> some View {
        summaryCard {
            VacationInfoRow(
                title: "Return date",
                value: range.formattedReturnDate(locale: locale) ?? "—",
                detail: "\(range.dayCount) inclusive \(range.dayCount == 1 ? "day" : "days")",
                systemImage: "arrow.uturn.forward"
            )
            planningZoneRow
            endBehaviorRow
        }
    }

    private var planningZoneRow: some View {
        VacationInfoRow(
            title: "Planning time zone",
            value: "\(zoneName) (\(planningZone))",
            detail: "Dates stay anchored to this home planning zone when you travel.",
            systemImage: "globe"
        )
    }

    private var endBehaviorRow: some View {
        VacationInfoRow(
            title: "End behavior",
            value: endBehaviorText,
            detail: "Paused plans are not deleted, skipped, or automatically rescheduled.",
            systemImage: "info.circle"
        )
    }

    private func summaryCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) { content() }
            .padding(Theme.Spacing.space4)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                    .stroke(Theme.strokeSubtle, lineWidth: 1)
            )
    }

    private var endEarlyPicker: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("When should normal plans resume?")
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textPrimary)

            Picker("Resume", selection: $resumeToday) {
                Text("Tomorrow (today stays paused)").tag(false)
                Text("Today").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("vacation.endEarly.resumePicker")

            if resumeToday {
                VacationNoticeView(
                    text: "Today’s still-unresolved, unstarted eligible commitments become active. Started, completed, skipped, and recorded activities stay unchanged.",
                    systemImage: "exclamationmark.triangle",
                    tone: .warning
                )
            }
        }
    }

    private var reviewButton: some View {
        Button("Review changes") {
            guard let reviewRequest = makeReviewRequest() else { return }
            self.reviewRequest = reviewRequest
            showingReview = true
        }
        .buttonStyle(PrimaryButtonStyle())
        .frame(maxWidth: .infinity)
        .disabled(!canReview)
        .accessibilityIdentifier("vacation.reviewChanges")
    }

    private var navigationTitle: String {
        switch request.mode {
        case .create: return "Set vacation"
        case .edit: return "Edit vacation"
        case .endEarly: return "End vacation early"
        }
    }

    private var currentWindow: VacationWindow? {
        switch request.mode {
        case .create: return nil
        case .edit(let window, _): return window
        case .endEarly(let window): return window
        }
    }

    private var isEndEarly: Bool {
        if case .endEarly = request.mode { return true }
        return false
    }

    private var isEditingActive: Bool {
        if case .edit(_, let isActive) = request.mode { return isActive }
        return false
    }

    private var civilStart: String {
        VacationDates.planningDate(for: startDate, in: viewModel.planningTimeZone)
    }

    private var civilLast: String {
        VacationDates.planningDate(for: lastAwayDate, in: viewModel.planningTimeZone)
    }

    private var draft: VacationEditorDraft {
        VacationEditorDraft(
            startDate: civilStart,
            lastAwayDate: civilLast,
            trainingScope: trainingScope,
            mealsScope: mealsScope,
            resumeToday: resumeToday,
            locale: locale
        )
    }

    private var tomorrow: String {
        draft.tomorrow(after: viewModel.planningDate)
    }

    private var scopesChanged: Bool {
        guard let currentWindow else { return false }
        return Set(draft.selectedScopes) != currentWindow.scopeSet
    }

    private var lastAwayChanged: Bool {
        guard let currentWindow else { return false }
        return civilLast != currentWindow.lastAwayDate
    }

    private var hasChanges: Bool {
        draft.hasChanges(mode: request.mode)
    }

    private var validationMessage: String? {
        draft.validationMessage(mode: request.mode, planningDate: viewModel.planningDate)
    }

    private var canReview: Bool {
        viewModel.snapshot != nil && validationMessage == nil
    }

    private var zoneName: String {
        viewModel.planningTimeZone.localizedName(for: .standard, locale: locale)
            ?? viewModel.planningTimeZone.identifier
    }

    private var endBehaviorText: String {
        if isEndEarly {
            return resumeToday
                ? "Today’s eligible plans resume today; earlier away days stay paused."
                : "Today stays paused; normal plans resume tomorrow, \(formatted(tomorrow))."
        }
        if isEditingActive {
            return "Changes apply starting tomorrow, \(formatted(tomorrow)); earlier away days stay as saved."
        }
        if let returnDate {
            return "Normal plans resume automatically on \(formatted(returnDate)) and no paused plan is shifted."
        }
        return "Normal plans resume automatically after the last away day and no paused plan is shifted."
    }

    private var returnDate: String? {
        VacationDateRange(
            startDate: civilStart,
            lastAwayDate: civilLast,
            planningTimeZone: planningZone
        )?.returnDate
    }

    private func formatted(_ date: String) -> String {
        VacationDateText.format(date, template: "EEE, MMM d", locale: locale) ?? date
    }

    private func makeReviewRequest() -> VacationReviewRequest? {
        guard canReview,
              let change = draft.changeRequest(mode: request.mode, planningDate: viewModel.planningDate)
        else { return nil }
        switch request.mode {
        case .create:
            return VacationReviewRequest(
                change: change,
                title: "Review vacation",
                detail: "\(formatted(civilStart)) – \(formatted(civilLast))",
                resumeToday: false,
                saveTitle: "Save vacation"
            )
        case .edit:
            return VacationReviewRequest(
                change: change,
                title: "Review vacation changes",
                detail: "\(formatted(civilStart)) – \(formatted(civilLast))",
                resumeToday: false,
                saveTitle: "Save changes"
            )
        case .endEarly:
            return VacationReviewRequest(
                change: change,
                title: resumeToday ? "Resume today" : "End vacation early",
                detail: resumeToday
                    ? "Resume today · earlier away days stay paused"
                    : "Resume tomorrow · today stays paused",
                resumeToday: resumeToday,
                saveTitle: resumeToday ? "Resume today" : "End vacation early"
            )
        }
    }

    private static func date(from civilDate: String, in timeZone: TimeZone) -> Date {
        VacationDates.startOfDay(for: civilDate, in: timeZone) ?? Date()
    }
}

#Preview("Create") {
    NavigationStack {
        VacationEditorView(
            viewModel: VacationViewModel(apiClient: MockAPIClient()),
            request: VacationEditorRequest(mode: .create)
        )
    }
    .preferredColorScheme(.light)
}
