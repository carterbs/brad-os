import SwiftUI
import Foundation
import BradOSCore

struct VacationReviewView: View {
    let viewModel: VacationViewModel
    let request: VacationReviewRequest
    var onSaved: () -> Void = {}

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var preview: VacationPreview?
    @State private var confirmed = false
    @State private var isPreviewing = true
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var outcome: VacationSaveOutcome?
    @State private var savedSnapshot: VacationSnapshot?
    @State private var mutationId = UUID().uuidString
    @State private var showingResumeTodayAlert = false

    private var locale: Locale { .current }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.space5) {
                if let savedSnapshot {
                    savedConfirmation(savedSnapshot)
                } else {
                    header
                    if isPreviewing && preview == nil {
                        ProgressView("Checking what will change...")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Theme.Spacing.space5)
                    } else if let preview {
                        previewContent(preview)
                        saveSection(preview)
                    } else if case .conflict(_) = outcome {
                        conflictSection
                    } else if let errorMessage {
                        VacationNoticeView(
                            text: errorMessage,
                            systemImage: "exclamationmark.triangle",
                            tone: .warning,
                            actionTitle: "Retry preview",
                            action: { Task { await loadPreview() } }
                        )
                    }
                }
            }
            .padding(Theme.Spacing.space5)
        }
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle(request.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task { await loadPreview() }
        .alert("Resume today?", isPresented: $showingResumeTodayAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Resume today") { Task { await performSave() } }
        } message: {
            Text(resumeTodayImpactMessage)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Text(request.detail)
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Text("Preview only. Nothing changes until you save and the server confirms the new revision.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func previewContent(_ preview: VacationPreview) -> some View {
        effectiveSection(preview)
        trainingSection(preview.training)
        mealsSection(preview.meals)
        unchangedSection(preview.unchanged)

        if let errorMessage {
            VacationNoticeView(text: errorMessage, tone: .warning)
        }
    }
}

extension VacationReviewView {
    fileprivate func effectiveSection(_ preview: VacationPreview) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Effective dates")

            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                effectiveDateRows(preview)
                VacationInfoRow(
                    title: "Planning time zone",
                    value: preview.planningTimeZone,
                    detail: "Dates stay anchored to this zone when you travel.",
                    systemImage: "globe"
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

    @ViewBuilder
    fileprivate func effectiveDateRows(_ preview: VacationPreview) -> some View {
        VacationInfoRow(
            title: "Changes apply from",
            value: formatted(preview.effectiveDate),
            detail: preview.effectiveDate == preview.planningDate
                ? "Planning date \(formatted(preview.planningDate))"
                : "Earlier away dates stay as saved.",
            systemImage: "calendar.badge.clock"
        )

        if preview.action == .cancel, preview.days == 0 {
            VacationInfoRow(
                title: "Vacation dates",
                value: "No vacation dates remain",
                systemImage: "calendar.badge.minus"
            )
        } else if preview.action == .cancel {
            VacationInfoRow(
                title: "Resume",
                value: formatted(preview.effectiveDate),
                detail: "Earlier away days stay paused.",
                systemImage: "arrow.uturn.forward"
            )
        } else if preview.days > 0 {
            VacationInfoRow(
                title: "Inclusive days",
                value: "\(preview.days) \(preview.days == 1 ? "day" : "days")",
                detail: preview.returnDate.map { "Return date \(formatted($0))" } ?? "No return date",
                systemImage: "airplane"
            )
        } else if let returnDate = preview.returnDate {
            VacationInfoRow(
                title: "Return date",
                value: formatted(returnDate),
                systemImage: "arrow.uturn.forward"
            )
        } else {
            VacationInfoRow(
                title: "Vacation dates",
                value: "No vacation dates remain",
                systemImage: "calendar.badge.minus"
            )
        }
    }

    fileprivate func trainingSection(_ training: VacationTrainingPreview) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Training")

            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                liftPreview(training)
                Divider().overlay(Theme.divider)
                ridePreview(training)

                if !training.inProgressWorkoutIds.isEmpty {
                    Divider().overlay(Theme.divider)
                    inProgressPreview(training.inProgressWorkoutIds)
                }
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

    fileprivate func liftPreview(_ training: VacationTrainingPreview) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack {
                Text("Native lifts")
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                VacationStatusBadge(
                    text: training.liftCoverage == .complete ? "Covered" : "Unknown",
                    systemImage: training.liftCoverage == .complete ? "checkmark.circle" : "questionmark.circle",
                    tone: training.liftCoverage == .complete ? .success : .warning
                )
            }

            if training.liftCoverage == .complete {
                Text(training.liftIds.isEmpty
                    ? "No unstarted native lifts in this range."
                    : "\(training.liftIds.count) unstarted \(training.liftIds.count == 1 ? "lift" : "lifts") will be paused.")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                identifierList(training.liftIds)
            } else {
                Text("Lift schedule coverage is unknown. Refresh before relying on this count.")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .accessibilityIdentifier("vacation.preview.lifts")
    }

    fileprivate func ridePreview(_ training: VacationTrainingPreview) -> some View {
        let coverage = training.rideCoverage
        return VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack {
                Text("Planned rides")
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                VacationCoverageBadge(coverage: .init(coverage.status))
            }

            Text(VacationCopy.coverageDetail(status: coverage.status.rawValue, unknownCount: coverage.unknownDates.count))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if coverage.status == .complete {
                Text(training.rideIds.isEmpty
                    ? "No planned rides in covered dates."
                    : "\(training.rideIds.count) planned \(training.rideIds.count == 1 ? "ride" : "rides") will be paused.")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            } else if !training.rideIds.isEmpty {
                Text("\(training.rideIds.count) planned \(training.rideIds.count == 1 ? "ride is" : "rides are") known in covered dates.")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
            identifierList(training.rideIds)

            if !training.changedDates.isEmpty {
                Text("Changed dates: \(training.changedDates.map(formatted).joined(separator: ", "))")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("vacation.preview.rides")
    }

    fileprivate func inProgressPreview(_ ids: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Label("In-progress workouts stay available", systemImage: "play.circle")
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textPrimary)
            Text("Continuing or finishing an active workout is unchanged by vacation.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            identifierList(ids)
        }
        .accessibilityIdentifier("vacation.preview.inProgress")
    }

    fileprivate func mealsSection(_ meals: VacationMealsPreview) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Meals")

            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                if meals.weeks.isEmpty {
                    Text("No meal dates change.")
                        .font(Theme.Font.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                } else {
                    ForEach(meals.weeks, id: \.weekStart) { week in
                        weekPreview(week)
                    }
                }

                Text("Saved meal plans and home-day assignments stay unchanged. Away days are marked, not deleted.")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Theme.Spacing.space4)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                    .stroke(Theme.strokeSubtle, lineWidth: 1)
            )
        }
        .accessibilityIdentifier("vacation.preview.meals")
    }

    fileprivate func weekPreview(_ week: VacationMealsWeekPreview) -> some View {
        let weekLabel = VacationDateText.format(week.weekStart, template: "MMM d", locale: locale) ?? week.weekStart
        let days = VacationDateText.weekdayNames(for: week.awayDayIndices, locale: locale)
        return VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text("Week of \(weekLabel)")
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textPrimary)
            if week.awayDayIndices.isEmpty {
                Text("No away meal days.")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            } else if week.awayDayIndices.count == 7 {
                Text(VacationMealCopy.allAwayTitle)
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                Text("Away: \(days.joined(separator: ", "))")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    fileprivate func unchangedSection(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "What stays unchanged")

            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                        Image(systemName: "checkmark")
                            .font(.system(size: Theme.Typography.iconSM, weight: .semibold))
                            .foregroundStyle(Theme.success)
                            .frame(width: Theme.Dimensions.iconFrameSM)
                            .accessibilityHidden(true)
                        Text(item)
                            .font(Theme.Font.subheadline)
                            .foregroundStyle(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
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

    @ViewBuilder
    fileprivate var conflictSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            VacationNoticeView(
                text: "\(VacationCopy.conflictMessage) Latest saved revision: \(latestSnapshotSummary).",
                systemImage: "exclamationmark.arrow.triangle.2.circlepath",
                tone: .warning
            )
            Button("Preview against latest") {
                Task { await loadPreview() }
            }
            .buttonStyle(SecondaryButtonStyle())
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("vacation.reviewLatest")
        }
    }

    fileprivate var pendingSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            VacationNoticeView(
                text: "Save could not be confirmed yet. Retry verification; this won’t create a duplicate vacation.",
                systemImage: "clock.arrow.circlepath",
                tone: .warning
            )
            Button("Retry verification") {
                Task { await retryPending() }
            }
            .buttonStyle(SecondaryButtonStyle())
            .frame(maxWidth: .infinity)
            .disabled(isSaving)
            .accessibilityIdentifier("vacation.retryVerification")
        }
    }

    @ViewBuilder
    fileprivate func saveSection(_ preview: VacationPreview) -> some View {
        if case .verificationPending(_) = outcome {
            pendingSection
        } else if case .conflict(_) = outcome {
            conflictSection
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                if !previewMatchesSnapshot(preview) {
                    VacationNoticeView(text: VacationCopy.conflictMessage, tone: .warning)
                    Button("Preview against latest") {
                        Task { await loadPreview() }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .frame(maxWidth: .infinity)
                }

                Toggle("Confirm these vacation changes", isOn: $confirmed)
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .tint(Theme.interactivePrimary)
                    .frame(minHeight: Theme.Dimensions.tapMin)
                    .accessibilityIdentifier("vacation.confirmChanges")

                Button(saveButtonTitle) {
                    if request.resumeToday {
                        showingResumeTodayAlert = true
                    } else {
                        Task { await performSave() }
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: .infinity)
                .disabled(!confirmed || isSaving || !previewMatchesSnapshot(preview))
                .accessibilityIdentifier("vacation.save")

                if isSaving {
                    ProgressView("Saving and verifying...")
                        .frame(maxWidth: .infinity)
                }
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

    fileprivate func savedConfirmation(_ snapshot: VacationSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Label("Vacation saved", systemImage: "checkmark.circle.fill")
                .font(Theme.Font.section)
                .foregroundStyle(Theme.success)

            Text("Revision \(snapshot.revision) was verified by the server. The updated vacation state is now active in the app.")
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if let window = snapshot.windows.first(where: { $0.lastAwayDate >= snapshot.planningDate }) {
                VacationInfoRow(
                    title: "Saved dates",
                    value: window.formattedRange(planningTimeZone: snapshot.planningTimeZone, locale: locale),
                    detail: window.scopeSummary(),
                    systemImage: "calendar.badge.checkmark"
                )
            } else {
                VacationInfoRow(
                    title: "Saved state",
                    value: "No vacation dates remain",
                    systemImage: "calendar.badge.minus"
                )
            }

            Button("Done", action: onSaved)
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("vacation.done")
        }
        .padding(Theme.Spacing.space4)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.strokeSubtle, lineWidth: 1)
        )
    }

    @ViewBuilder
    fileprivate func identifierList(_ ids: [String]) -> some View {
        if !ids.isEmpty {
            Text(ids.joined(separator: ", "))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("IDs: \(ids.joined(separator: ", "))")
        }
    }

    fileprivate var saveButtonTitle: String {
        request.saveTitle
    }

    fileprivate var resumeTodayImpactMessage: String {
        guard let preview else {
            return "Only plans you haven’t started or resolved today will resume. Earlier away days stay paused."
        }
        let training = preview.training
        if training.liftCoverage == .complete, training.rideCoverage.status == .complete {
            return "Today you can resume \(training.liftIds.count) \(training.liftIds.count == 1 ? "lift" : "lifts") and \(training.rideIds.count) \(training.rideIds.count == 1 ? "ride" : "rides")."
                + " Started, completed, skipped, and recorded activities stay unchanged."
        }
        return "Only plans you haven’t started or resolved today will resume. Refresh to verify the counts."
                + " Started, completed, skipped, and recorded activities stay unchanged."
    }

    fileprivate var latestSnapshotSummary: String {
        guard let snapshot = viewModel.conflictSnapshot ?? viewModel.snapshot else {
            return "unavailable"
        }
        let windows = snapshot.windows.filter { $0.lastAwayDate >= snapshot.planningDate }
        guard !windows.isEmpty else { return "no scheduled vacation" }
        return windows.map {
            "\($0.formattedRange(planningTimeZone: snapshot.planningTimeZone, locale: locale)) (\($0.scopeSummary()))"
        }.joined(separator: "; ")
    }

    fileprivate func formatted(_ date: String) -> String {
        VacationDateText.format(date, template: "EEE, MMM d", locale: locale) ?? date
    }

    fileprivate func previewMatchesSnapshot(_ preview: VacationPreview) -> Bool {
        guard viewModel.preview == preview else { return false }
        guard let snapshot = viewModel.snapshot else { return true }
        return preview.revision == snapshot.revision
    }

    fileprivate func loadPreview() async {
        isPreviewing = true
        preview = nil
        errorMessage = nil
        outcome = nil
        confirmed = false
        mutationId = UUID().uuidString
        let loaded = await viewModel.preview(request.change)
        preview = loaded
        if loaded == nil {
            errorMessage = viewModel.error?.localizedDescription ?? "Couldn’t preview vacation changes."
        }
        isPreviewing = false
    }

    fileprivate func performSave() async {
        guard let preview, confirmed, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        let mutation = VacationMutationRequest(
            expectedRevision: preview.revision,
            mutationId: mutationId,
            change: request.change
        )
        let result = await viewModel.save(mutation)
        isSaving = false
        handle(result)
    }

    fileprivate func retryPending() async {
        isSaving = true
        let result = await viewModel.retryPendingMutation()
        isSaving = false
        handle(result)
    }

    fileprivate func handle(_ result: VacationSaveOutcome) {
        outcome = result
        switch result {
        case .saved(let snapshot):
            savedSnapshot = snapshot
            confirmed = false
        case .conflict(_):
            preview = nil
            confirmed = false
            errorMessage = nil
        case .verificationPending(_):
            confirmed = false
        case .rejected(let code, let message):
            errorMessage = code == .vacationUnavailable ? VacationCopy.unavailableMutationMessage : message
        }
    }
}
#Preview("Review") {
    let change = VacationChangeRequest(
        action: .create,
        startDate: "2027-01-16",
        lastAwayDate: "2027-01-24",
        scopes: [.training, .meals]
    )
    let request = VacationReviewRequest(
        change: change,
        title: "Review vacation",
        detail: "Jan 16–24, 2027",
        resumeToday: false,
        saveTitle: "Save vacation"
    )
    NavigationStack {
        VacationReviewView(viewModel: VacationViewModel(apiClient: MockAPIClient()), request: request)
    }
    .preferredColorScheme(.light)
}
