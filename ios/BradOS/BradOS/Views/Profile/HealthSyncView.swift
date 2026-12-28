// swiftlint:disable file_length type_body_length function_body_length
import SwiftUI
import BradOSCore

/// View for HealthKit sync controls, including the authenticated Apple Health history import.
struct HealthSyncView: View {
    @EnvironmentObject private var syncService: HealthSyncBridge
    @EnvironmentObject private var viewModel: HealthHistorySyncViewModel
    @State private var syncingType: SyncType?
    @State private var lastResult: String?
    @State private var showResetConfirm = false
    @State private var signInEmail = ""
    @State private var signInPassword = ""
    @State private var removalMode: RemovalMode?

    private static let backfillResetMessage =
        "This will clear backfill flags so the next sync re-downloads " +
        "all historical HRV, RHR, and sleep data from HealthKit (up to 10 years)."

    private static let historyDisclosure =
        "BradOS uploads 30-day daily step totals and logged walking minutes, " +
        "completed workouts, body-fat and lean-mass readings, Apple cardio fitness, " +
        "one-minute heart-rate recovery, and overnight respiratory rate and wrist temperature. " +
        "Routes, location, raw sensor streams, and arbitrary Health metadata are never uploaded. " +
        "Removing imported data deletes only BradOS copies; Apple Health source records stay intact."

    private enum SyncType: String {
        case all = "All"
        case recovery = "Recovery"
        case weight = "Weight"
        case hrv = "HRV"
        case rhr = "RHR"
        case sleep = "Sleep"
    }

    private enum RemovalMode: String, Identifiable {
        case disconnect
        case delete
        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space6) {
                appleHealthHistorySection

                // Legacy Status
                statusSection

                // Legacy Sync Buttons
                syncButtonsSection

                // Backfill Reset
                backfillSection
            }
            .padding(Theme.Spacing.space5)
        }
        .background(AuroraBackground().ignoresSafeArea())
        .navigationTitle("Health Sync")
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(.hidden, for: .navigationBar)
        .alert("Reset Backfill?", isPresented: $showResetConfirm) {
            Button("Reset", role: .destructive) {
                syncService.resetBackfill()
                lastResult = "Backfill flags reset. Next sync will re-sync all historical data."
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.backfillResetMessage)
        }
        .confirmationDialog(
            removalTitle,
            isPresented: Binding(
                get: { removalMode != nil },
                set: { if !$0 { removalMode = nil } }
            ),
            titleVisibility: .visible
        ) {
            if removalMode == .disconnect {
                Button("Turn Off New Uploads") {
                    Task { await viewModel.disconnect(keepImportedData: true) }
                }
            } else if removalMode == .delete {
                Button("Remove Imported Data", role: .destructive) {
                    Task { await viewModel.disconnect(keepImportedData: false) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removalMessage)
        }
        .task {
            await viewModel.bindAccount(uid: viewModel.uid)
        }
    }

    private var removalTitle: String {
        removalMode == .delete ? "Remove imported Apple Health data?" : "Turn off new uploads?"
    }

    private var removalMessage: String {
        removalMode == .delete
            ? "This deletes previously imported records from BradOS. Apple Health source records remain untouched. If removal is interrupted you can retry it."
            : "Existing imported history stays in BradOS, but new Apple Health changes will not upload until you enroll again."
    }

    // MARK: - Apple Health History

    private var appleHealthHistorySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Apple Health History")

            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                Text(Self.historyDisclosure)
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let issue = viewModel.serverIssue {
                    notice(issue, color: Theme.warning)
                }

                if let error = viewModel.lastError {
                    notice(error, color: Theme.destructive)
                }

                if !viewModel.isSignedIn {
                    accountSignIn
                } else {
                    signedInAccount
                    historyStatusContent
                }
            }
            .daymarkSection()
        }
    }

    private var accountSignIn: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Owner Account")
                .font(.headline)
                .foregroundColor(Theme.textPrimary)
            Text("Sign in with the externally provisioned owner account. BradOS does not offer account creation or store your password.")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Email", text: $signInEmail)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .textFieldStyle(.roundedBorder)
            SecureField("Password", text: $signInPassword)
                .textContentType(.password)
                .textFieldStyle(.roundedBorder)
            Button {
                Task { await viewModel.signIn(email: signInEmail, password: signInPassword) }
            } label: {
                HStack {
                    if viewModel.isAuthWorking {
                        ProgressView().tint(Theme.textPrimary)
                    }
                    Text("Sign In")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(Theme.Spacing.space3)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.interactivePrimary)
            .disabled(viewModel.isAuthWorking)
            if let error = viewModel.authError {
                notice(error, color: Theme.destructive)
            }
        }
        .padding(Theme.Spacing.space4)
        .daymarkListGroup()
    }

    private var signedInAccount: some View {
        HStack(spacing: Theme.Spacing.space3) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .foregroundColor(Theme.success)
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.email ?? "Owner account")
                    .font(.subheadline)
                    .foregroundColor(Theme.textPrimary)
                Text("Reporting time zone: \(viewModel.reportingTimeZoneLabel)")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
            }
            Spacer()
            Button("Sign Out") {
                viewModel.signOut()
            }
            .font(.caption)
            .foregroundColor(Theme.textSecondary)
        }
    }

    @ViewBuilder
    private var historyStatusContent: some View {
        if viewModel.isSyncing {
            HStack(spacing: Theme.Spacing.space2) {
                ProgressView().tint(Theme.interactivePrimary)
                Text("Syncing Apple Health history...")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
            }
        }

        let needsAction = viewModel.localState.deletionPending
            || viewModel.localState.requiresReenrollment
        let enabled = viewModel.isEnabled || needsAction
        if !enabled {
            previewSetupContent
        } else {
            enabledStatusContent
        }
    }

    @ViewBuilder
    private var previewSetupContent: some View {
        Button {
            Task { await viewModel.requestAuthorizationAndPreview() }
        } label: {
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: "heart.text.square")
                Text(viewModel.preview == nil ? "Request Access & Preview 30 Days" : "Refresh Preview")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(Theme.Spacing.space3)
        }
        .buttonStyle(.bordered)
        .tint(Theme.interactivePrimary)
        .disabled(viewModel.isRefreshing)

        if let preview = viewModel.preview {
            previewView(preview)
            Button {
                Task { await viewModel.enableAndImport() }
            } label: {
                HStack(spacing: Theme.Spacing.space2) {
                    Image(systemName: "arrow.down.to.line")
                    Text(viewModel.localState.enrolled ? "Resume Apple Health Import" : "Enable Apple Health Import")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(Theme.Spacing.space3)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.interactivePrimary)
            .disabled(viewModel.isSyncing)
        }
    }

    private func previewView(_ preview: HealthHistoryPreview) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Last \(preview.windowDays) days in \(preview.reportingTimeZone)")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
            VStack(spacing: 0) {
                ForEach(Array(preview.groups.enumerated()), id: \.offset) { index, group in
                    if index > 0 { Divider().background(Theme.divider) }
                    previewGroupRow(group)
                }
            }
            .daymarkListGroup()
        }
    }

    private func previewGroupRow(_ group: HealthHistoryPreview.GroupPreview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(group.group.title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                Text(availabilityLabel(group.availability))
                    .font(.caption)
                    .foregroundColor(availabilityColor(group.availability))
            }
            Text("\(group.bucketCount) usable buckets, \(group.sampleCount) samples")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
            if let start = group.dateStart, let end = group.dateEnd {
                Text("\(start) to \(end)")
                    .font(.caption2)
                    .foregroundColor(Theme.textTertiary)
            }
            if let message = group.message {
                Text(message)
                    .font(.caption2)
                    .foregroundColor(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Spacing.space3)
    }

    private var enabledStatusContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(Theme.success)
                Text(viewModel.localState.enabled ? "Apple Health import is on" : "Apple Health uploads are paused")
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                if viewModel.localState.requiresReenrollment {
                    Button("Re-enroll") {
                        Task { await viewModel.reenroll() }
                    }
                    .font(.caption)
                }
            }

            if viewModel.localState.requiresReenrollment {
                notice("Another device is the active writer. Re-enroll this device to continue uploading.", color: Theme.warning)
            }
            if viewModel.localState.deletionPending {
                notice("Imported data removal is pending.", color: Theme.warning)
                Button("Retry Removal") {
                    Task { await viewModel.retryDeletion() }
                }
                .font(.caption)
            }
            if !viewModel.localState.uncertainGroups.isEmpty {
                notice(
                    "Some aggregate data is preserved while Health access or cached sample membership is uncertain.",
                    color: Theme.warning
                )
            }

            let canLeave = viewModel.canLeaveScreen
            Text(canLeave
                 ? "Backfill is caught up. You can leave this screen; the next incremental sync runs automatically."
                 : "Keep BradOS open while the current batch finishes. Interrupted work resumes when you return or press Sync Now.")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                Task { await viewModel.syncNow() }
            } label: {
                HStack(spacing: Theme.Spacing.space2) {
                    Image(systemName: "arrow.clockwise")
                    Text(viewModel.localState.pendingWork ? "Resume / Sync Now" : "Sync Now")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(Theme.Spacing.space3)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.interactivePrimary)
            .disabled(viewModel.isSyncing)

            historyGroupStatusList

            if let last = viewModel.serverStatus?.lastSuccessfulCommitAt
                ?? viewModel.localState.lastSuccessfulIncrementalAt.map(HealthHistoryDates.instantString) {
                Text("Last successful sync: \(last)")
                    .font(.caption)
                    .foregroundColor(Theme.textTertiary)
            }

            HStack(spacing: Theme.Spacing.space2) {
                Button("Turn Off Uploads") {
                    removalMode = .disconnect
                }
                .font(.caption)
                .buttonStyle(.bordered)

                Button("Remove Imported Data", role: .destructive) {
                    removalMode = .delete
                }
                .font(.caption)
                .buttonStyle(.bordered)
            }
        }
    }

    private var historyGroupStatusList: some View {
        VStack(spacing: 0) {
            ForEach(Array(HealthHistoryGroup.allCases.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider().background(Theme.divider) }
                groupStatusRow(group)
            }
        }
        .daymarkListGroup()
    }

    private func groupStatusRow(_ group: HealthHistoryGroup) -> some View {
        let serverGroup = viewModel.serverStatus?.groups[group.rawValue]
        let checkpoint = viewModel.localState.checkpoints[group.rawValue]
        let availability = serverGroup?.availability ?? checkpoint?.availability ?? .none
        let coverageStart = serverGroup?.coverageStart ?? checkpoint?.coverageStart
        let coverageEnd = serverGroup?.coverageEnd ?? checkpoint?.coverageEnd
        let completed = checkpoint?.completedWindowKeys.count ?? 0
        let lastCommit = serverGroup?.lastSuccessfulCommitAt
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(group.title)
                    .font(.subheadline)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                Text(availabilityLabel(availability))
                    .font(.caption)
                    .foregroundColor(availabilityColor(availability))
            }
            if let start = coverageStart, let end = coverageEnd {
                Text("Coverage \(start) to \(end)")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
            } else {
                Text("No readable coverage recorded yet")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
            }
            HStack {
                if completed > 0 {
                    Text("\(completed) windows committed")
                        .font(.caption2)
                        .foregroundColor(Theme.textTertiary)
                }
                Spacer()
                if let lastCommit {
                    Text("Synced \(lastCommit.prefix(16))")
                        .font(.caption2)
                        .foregroundColor(Theme.textTertiary)
                }
            }
        }
        .padding(Theme.Spacing.space3)
    }

    private func availabilityLabel(_ availability: HealthHistoryAvailability) -> String {
        switch availability {
        case .full: return "Full"
        case .partial: return "Partial"
        case .none: return "No samples"
        case .unsupported: return "Unsupported"
        case .error: return "Temporary error"
        }
    }

    private func availabilityColor(_ availability: HealthHistoryAvailability) -> Color {
        switch availability {
        case .full: return Theme.success
        case .partial: return Theme.warning
        case .none, .unsupported: return Theme.textTertiary
        case .error: return Theme.destructive
        }
    }

    private func notice(_ message: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space2) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(color)
            Text(message)
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Legacy Status Section

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: Theme.Typography.cardHeaderIcon))
                    .foregroundColor(Theme.interactivePrimary)
                    .frame(width: Theme.Dimensions.iconFrameMD, height: Theme.Dimensions.iconFrameMD)
                    .background(Theme.interactivePrimary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))

                Text("Sync Status")
                    .font(.title3)
                    .fontWeight(.semibold)
                    .foregroundColor(Theme.textPrimary)
            }

            if let result = lastResult {
                Text(result)
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if syncingType != nil {
                HStack(spacing: Theme.Spacing.space2) {
                    ProgressView()
                        .tint(Theme.interactivePrimary)
                    Text("Syncing \(syncingType?.rawValue ?? "")...")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }
            }

            if let lastSync = syncService.lastSyncDate {
                HStack(spacing: Theme.Spacing.space2) {
                    Image(systemName: "clock")
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                    Text("Last sync: \(lastSync, style: .relative) ago")
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                }
            }

            if syncService.latestReport.hasAnyOutcome {
                HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                    Image(
                        systemName: syncService.latestReport.hasProblems
                            ? "exclamationmark.triangle.fill"
                            : "checkmark.circle.fill"
                    )
                        .font(.caption)
                        .foregroundColor(syncService.latestReport.hasProblems ? Theme.warning : Theme.success)
                    Text(syncService.latestReport.summary)
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .daymarkSection()
    }

    // MARK: - Sync Buttons

    private var syncButtonsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Force Sync")

            VStack(spacing: 0) {
                syncRow(
                    title: "Sync All",
                    subtitle: "Recovery, weight, HRV, RHR, and sleep",
                    icon: "arrow.triangle.2.circlepath",
                    color: Theme.interactivePrimary,
                    type: .all
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "Recovery",
                    subtitle: "Today's HRV, RHR, sleep score",
                    icon: "heart.text.square.fill",
                    color: Theme.success,
                    type: .recovery
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "Weight",
                    subtitle: "Last 90 days from HealthKit",
                    icon: "scalemass.fill",
                    color: Theme.textSecondary,
                    type: .weight
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "HRV",
                    subtitle: "Heart rate variability history",
                    icon: "waveform.path.ecg",
                    color: Theme.interactivePrimary,
                    type: .hrv
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "RHR",
                    subtitle: "Resting heart rate history",
                    icon: "heart.fill",
                    color: Theme.destructive,
                    type: .rhr
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "Sleep",
                    subtitle: "Sleep stages and duration history",
                    icon: "bed.double.fill",
                    color: Theme.interactiveSecondary,
                    type: .sleep
                )
            }
            .daymarkListGroup()
        }
    }

    private func syncRow(
        title: String,
        subtitle: String,
        icon: String,
        color: Color,
        type: SyncType
    ) -> some View {
        Button {
            Task { await performSync(type: type) }
        } label: {
            HStack(spacing: Theme.Spacing.space4) {
                Image(systemName: icon)
                    .foregroundColor(color)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .foregroundColor(Theme.textPrimary)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer()

                if syncingType == type {
                    ProgressView()
                        .tint(color)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.textTertiary)
                }
            }
            .padding(Theme.Spacing.space4)
            .frame(minHeight: Theme.Dimensions.listRowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(syncingType != nil)
    }

    // MARK: - Backfill Section

    private var backfillSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Advanced")

            VStack(spacing: 0) {
                Button {
                    showResetConfirm = true
                } label: {
                    HStack(spacing: Theme.Spacing.space4) {
                        Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                            .foregroundColor(Theme.warning)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Reset Backfill")
                                .font(.headline)
                                .foregroundColor(Theme.textPrimary)
                            Text("Re-sync legacy history on next sync")
                                .font(.subheadline)
                                .foregroundColor(Theme.textSecondary)
                        }

                        Spacer()
                    }
                    .padding(Theme.Spacing.space4)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .daymarkListGroup()
        }
    }

    // MARK: - Sync Logic

    private func performSync(type: SyncType) async {
        syncingType = type
        lastResult = nil

        let startTime = Date()

        switch type {
        case .all:
            await syncService.sync()
        case .recovery:
            await syncService.forceSyncRecovery()
        case .weight:
            await syncService.forceSyncWeight()
        case .hrv:
            await syncService.forceSyncHRV()
        case .rhr:
            await syncService.forceSyncRHR()
        case .sleep:
            await syncService.forceSyncSleep()
        }

        let duration = Date().timeIntervalSince(startTime)
        syncingType = nil

        lastResult = "Sync attempt finished in \(String(format: "%.1f", duration))s"
    }
}
