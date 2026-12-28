import SwiftUI
import BradOSCore

extension HealthSyncView {
    // MARK: - Apple Health History

    var appleHealthHistorySection: some View {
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

    var accountSignIn: some View {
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

    var signedInAccount: some View {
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
    var historyStatusContent: some View {
        if viewModel.isSyncing {
            HStack(spacing: Theme.Spacing.space2) {
                ProgressView().tint(Theme.interactivePrimary)
                Text("Syncing Apple Health history...")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
            }
        }

        switch viewModel.syncMode {
        case .activeWriter, .staleWriter, .deletionPending:
            enabledStatusContent
        case .setup, .freshDeviceTakeover:
            previewSetupContent
        }
    }

    @ViewBuilder
    var previewSetupContent: some View {
        if viewModel.isFreshDeviceTakeover {
            notice(
                "Another device is already the active Apple Health writer for this account. This phone stays inactive until you review access and explicitly take over.",
                color: Theme.warning
            )
        }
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
                    Text(enableButtonTitle)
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

    var enableButtonTitle: String {
        if viewModel.isFreshDeviceTakeover {
            return "Take Over Apple Health Import"
        }
        return viewModel.localState.enrolled
            ? "Resume Apple Health Import"
            : "Enable Apple Health Import"
    }

    func previewView(_ preview: HealthHistoryPreview) -> some View {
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

    func previewGroupRow(_ group: HealthHistoryPreview.GroupPreview) -> some View {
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

    var enabledStatusContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            let isStale = viewModel.syncMode == .staleWriter
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: isStale ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundColor(isStale ? Theme.warning : Theme.success)
                Text(statusHeadline(isStale: isStale))
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
            }

            if isStale {
                notice("Another device took over the active writer identity. This phone stopped uploading and kept its local work until you explicitly re-enroll.", color: Theme.warning)
                Button {
                    Task { await viewModel.reenroll() }
                } label: {
                    HStack(spacing: Theme.Spacing.space2) {
                        Image(systemName: "person.badge.key")
                        Text("Re-enroll as Writer")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(Theme.Spacing.space3)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.interactivePrimary)
                .disabled(viewModel.isSyncing)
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

            if viewModel.syncMode == .activeWriter {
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
            }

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

    var historyGroupStatusList: some View {
        VStack(spacing: 0) {
            ForEach(Array(HealthHistoryGroup.allCases.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider().background(Theme.divider) }
                groupStatusRow(group)
            }
        }
        .daymarkListGroup()
    }

    func groupStatusRow(_ group: HealthHistoryGroup) -> some View {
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

    func availabilityLabel(_ availability: HealthHistoryAvailability) -> String {
        switch availability {
        case .full: return "Full"
        case .partial: return "Partial"
        case .none: return "No samples"
        case .unsupported: return "Unsupported"
        case .error: return "Temporary error"
        }
    }

    func availabilityColor(_ availability: HealthHistoryAvailability) -> Color {
        switch availability {
        case .full: return Theme.success
        case .partial: return Theme.warning
        case .none, .unsupported: return Theme.textTertiary
        case .error: return Theme.destructive
        }
    }

    func statusHeadline(isStale: Bool) -> String {
        if isStale {
            return "This phone is no longer the active writer"
        }
        if viewModel.syncMode == .deletionPending {
            return "Imported data removal is pending"
        }
        return viewModel.localState.enabled
            ? "Apple Health import is on"
            : "Apple Health uploads are paused"
    }

    func notice(_ message: String, color: Color) -> some View {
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
}
