import SwiftUI
import BradOSCore

// MARK: - Strava Connection Sections

extension StravaConnectionView {

    // MARK: - Connected Account Section

    @ViewBuilder
    var connectedAccountSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Connected Account")

            VStack(spacing: 0) {
                HStack(spacing: Theme.Spacing.space4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Theme.success)
                        .font(.title2)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Strava Connected")
                            .font(.headline)
                            .foregroundColor(Theme.textPrimary)

                        if let athleteId = stravaAuth.athleteId {
                            Text("Athlete ID: \(athleteId)")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }

                    Spacer()
                }
                .padding(Theme.Spacing.space4)
                .frame(minHeight: Theme.Dimensions.listRowMinHeight)
            }
            .daymarkListGroup()
        }
    }

    // MARK: - Sync Status Section

    @ViewBuilder
    var syncStatusSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Sync Status")

            VStack(spacing: 0) {
                if let status = syncStatus {
                    syncSummaryRow(
                        label: "Last successful import",
                        value: formatSyncTimestamp(status.lastSuccessfulImportAt),
                        accessibilityIdentifier: "strava.lastSuccessfulImport"
                    )

                    Divider()
                        .background(Theme.strokeSubtle)

                    let outcome = status.lastOutcome == "success"
                        ? "Succeeded"
                        : status.lastOutcome == "failure" ? "Failed" : "No attempts yet"
                    let latestSync = status.lastAttemptAt.map {
                        "\(outcome) · \(formatSyncTimestamp($0))"
                    } ?? outcome
                    syncSummaryRow(
                        label: "Latest sync",
                        value: latestSync,
                        accessibilityIdentifier: "strava.latestSync"
                    )

                    if let error = status.lastError {
                        Divider()
                            .background(Theme.strokeSubtle)
                        HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(Theme.destructive)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(Theme.destructive)
                                .accessibilityIdentifier("strava.syncError")
                            Spacer(minLength: 0)
                        }
                        .padding(Theme.Spacing.space4)
                    }

                    if status.historyState == "empty" {
                        Divider()
                            .background(Theme.strokeSubtle)
                        Text("No cycling history was found in Strava.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Theme.Spacing.space4)
                    }
                } else if syncStatusRefreshFailed {
                    Text("Sync status couldn't be refreshed.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Spacing.space4)
                } else {
                    Text("Loading sync status…")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Spacing.space4)
                }

                Divider()
                    .background(Theme.strokeSubtle)

                HStack {
                    Text("Auto-sync")
                        .foregroundColor(Theme.textPrimary)
                    Spacer()
                    Text("Enabled")
                        .foregroundStyle(Theme.success)
                }
                .padding(Theme.Spacing.space4)
                .frame(minHeight: Theme.Dimensions.listRowMinHeight)

                Divider()
                    .background(Theme.strokeSubtle)

                HStack {
                    Text(
                        "New rides will automatically sync to BradOS " +
                        "as context for Today Coach."
                    )
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                }
                .padding(Theme.Spacing.space4)

                Divider()
                    .background(Theme.strokeSubtle)

                // Sync Now Button
                Button {
                    Task {
                        await syncHistoricalActivities()
                    }
                } label: {
                    HStack {
                        if isSyncing {
                            ProgressView()
                                .tint(Theme.textPrimary)
                                .scaleEffect(0.8)
                        } else {
                            Image(
                                systemName: "arrow.triangle.2.circlepath"
                            )
                        }
                        Text(
                            isSyncing
                                ? "Syncing..."
                                : "Sync Historical Rides"
                        )
                        Spacer()
                    }
                    .foregroundColor(
                        isSyncing ? Theme.textSecondary : Theme.interactivePrimary
                    )
                    .padding(Theme.Spacing.space4)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                }
                .disabled(isSyncing)

                // Sync Result
                if let result = syncResult {
                    Divider()
                        .background(Theme.strokeSubtle)

                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.success)
                        Text(result.message)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                    }
                    .padding(Theme.Spacing.space4)
                }

                if let error = syncError {
                    Divider()
                        .background(Theme.strokeSubtle)

                    HStack {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(Theme.destructive)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(Theme.destructive)
                        Spacer()
                    }
                    .padding(Theme.Spacing.space4)
                }
            }
            .daymarkListGroup()
        }
    }

    @ViewBuilder
    func syncSummaryRow(
        label: String,
        value: String,
        accessibilityIdentifier: String
    ) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .foregroundStyle(Theme.textPrimary)
            Spacer(minLength: Theme.Spacing.space3)
            Text(value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier(accessibilityIdentifier)
        }
        .font(.subheadline)
        .padding(Theme.Spacing.space4)
    }

    // MARK: - Disconnect Section

    @ViewBuilder
    var disconnectSection: some View {
        Button(role: .destructive) {
            Task {
                try? await stravaAuth.disconnect()
            }
        } label: {
            HStack {
                Spacer()
                Text("Disconnect Strava")
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(DestructiveButtonStyle())
    }

    // MARK: - Connect Section

    @ViewBuilder
    var connectSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            VStack(spacing: Theme.Spacing.space5) {
                // Strava Logo placeholder
                Image(systemName: "figure.outdoor.cycle")
                    .font(.system(size: 48))
                    .foregroundColor(Color.orange)

                Text("Connect Strava to give Today Coach context from your rides")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Theme.textSecondary)

                Button {
                    Task {
                        try? await stravaAuth.startOAuthFlow()
                    }
                } label: {
                    HStack {
                        Image(systemName: "link")
                        Text("Connect with Strava")
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.orange)
                    .foregroundStyle(.white)
                    .cornerRadius(Theme.CornerRadius.md)
                }
                .disabled(stravaAuth.isLoading)
                .opacity(stravaAuth.isLoading ? 0.5 : 1.0)

                if stravaAuth.isLoading {
                    ProgressView()
                        .tint(Theme.textPrimary)
                }

                if let error = stravaAuth.error {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(Theme.destructive)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(Theme.Spacing.space6)
            .daymarkSection()
        }
    }

    // MARK: - Features Section

    @ViewBuilder
    var featuresSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "What Gets Synced")

            VStack(spacing: 0) {
                FeatureRow(icon: "bicycle", text: "Ride activity data")

                Divider()
                    .background(Theme.strokeSubtle)

                FeatureRow(
                    icon: "bolt.fill",
                    text: "Power metrics (NP, TSS)"
                )

                Divider()
                    .background(Theme.strokeSubtle)

                FeatureRow(icon: "heart.fill", text: "Heart rate data")

                Divider()
                    .background(Theme.strokeSubtle)

                FeatureRow(
                    icon: "clock.fill",
                    text: "Ride duration and date"
                )
            }
            .daymarkListGroup()
        }
    }
}
