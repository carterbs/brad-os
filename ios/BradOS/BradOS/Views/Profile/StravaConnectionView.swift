import SwiftUI
import BradOSCore
import FirebaseAppCheck

struct StravaConnectionView: View {
    @EnvironmentObject var stravaAuth: StravaAuthService
    @Environment(\.apiClient) private var apiClient: any APIClientProtocol

    @State var isSyncing = false
    @State var syncResult: SyncResult?
    @State var syncError: String?
    @State var syncStatus: CyclingSyncStatus?
    @State var syncStatusRefreshFailed = false

    #if DEBUG
    @State private var showDebugTokenEntry = false
    @State private var debugAccessToken = ""
    @State private var debugRefreshToken = ""
    @State private var debugAthleteId = ""
    @State private var debugError: String?
    @State private var debugSuccess = false
    #endif

    struct SyncResult {
        let message: String
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space6) {
                if stravaAuth.isConnected {
                    // Connected Account Section
                    connectedAccountSection

                    // Sync Status Section
                    syncStatusSection

                    // Disconnect Section
                    disconnectSection
                } else {
                    // Connect Section
                    connectSection

                    // Features Section
                    featuresSection

                    #if DEBUG
                    // Debug Token Entry Section
                    debugTokenSection
                    #endif
                }
            }
            .padding(Theme.Spacing.space5)
        }
        .background(AuroraBackground().ignoresSafeArea())
        .navigationTitle("Strava")
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task(id: stravaAuth.isConnected) {
            if stravaAuth.isConnected {
                await refreshSyncStatus()
            }
        }
    }

    func syncHistoricalActivities() async {
        isSyncing = true
        syncResult = nil
        syncError = nil

        do {
            let response = try await syncStravaActivities()
            syncResult = SyncResult(
                message: response.message
            )
        } catch {
            syncError = error.localizedDescription
        }

        await refreshSyncStatus()
        isSyncing = false
    }

    func refreshSyncStatus() async {
        do {
            syncStatus = try await DefaultAPIClient.concrete.getCyclingSyncStatus()
            syncStatusRefreshFailed = false
        } catch {
            // Keep the last successfully loaded status visible when refresh fails.
            syncStatusRefreshFailed = true
        }
    }

    func formatSyncTimestamp(_ value: String?) -> String {
        guard let value else { return "Never" }

        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = fractionalFormatter.date(from: value)
            ?? ISO8601DateFormatter().date(from: value)
        return date?.formatted(date: .abbreviated, time: .shortened) ?? value
    }

    func syncStravaActivities() async throws -> (
        imported: Int, skipped: Int, message: String
    ) {
        // Use the concrete client for Strava sync (not in the shared protocol).
        let client = DefaultAPIClient.concrete
        let response = try await client.syncCyclingActivities()
        return (response.imported, response.skipped, response.message)
    }

    // MARK: - Debug Token Section

    #if DEBUG
    @ViewBuilder
    private var debugTokenSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Button {
                showDebugTokenEntry.toggle()
            } label: {
                HStack {
                    Image(systemName: "wrench.and.screwdriver")
                    Text("Developer: Inject Tokens")
                    Spacer()
                    Image(
                        systemName: showDebugTokenEntry
                            ? "chevron.up" : "chevron.down"
                    )
                }
                .foregroundColor(Theme.textSecondary)
                .padding(Theme.Spacing.space4)
            }
            .daymarkListGroup()

            if showDebugTokenEntry {
                VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                    Text("Get tokens from strava.com/settings/api")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)

                    TextField("Access Token", text: $debugAccessToken)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    TextField("Refresh Token", text: $debugRefreshToken)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    TextField("Athlete ID (from profile URL)", text: $debugAthleteId)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.numberPad)

                    Button {
                        injectDebugTokens()
                    } label: {
                        HStack {
                            Spacer()
                            Text("Inject Tokens")
                            Spacer()
                        }
                        .padding()
                        .background(Theme.interactivePrimary)
                        .foregroundStyle(.white)
                        .cornerRadius(Theme.CornerRadius.md)
                    }
                    .disabled(
                        debugAccessToken.isEmpty
                            || debugRefreshToken.isEmpty
                            || debugAthleteId.isEmpty
                    )

                    if let error = debugError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(Theme.destructive)
                    }

                    if debugSuccess {
                        Text("Tokens injected! Restart the view to see connection.")
                            .font(.caption)
                            .foregroundColor(Theme.success)
                    }
                }
                .padding(Theme.Spacing.space4)
                .daymarkListGroup()
            }
        }
    }

    func injectDebugTokens() {
        guard let athleteId = Int(debugAthleteId) else {
            debugError = "Athlete ID must be a number"
            return
        }

        do {
            try ServiceFactory.keychainService.injectStravaTokens(
                accessToken: debugAccessToken,
                refreshToken: debugRefreshToken,
                athleteId: athleteId
            )
            debugError = nil
            debugSuccess = true

            // Reload auth state
            Task { @MainActor in
                // Force the auth manager to reload
                stravaAuth.isConnected = true
                stravaAuth.athleteId = athleteId
            }
        } catch {
            debugError = error.localizedDescription
            debugSuccess = false
        }
    }
    #endif
}

// MARK: - Feature Row

struct FeatureRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: Theme.Spacing.space4) {
            Image(systemName: icon)
                .foregroundStyle(Color.orange)
                .frame(width: 24)

            Text(text)
                .foregroundColor(Theme.textPrimary)

            Spacer()
        }
        .padding(Theme.Spacing.space4)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
    }
}

#Preview {
    NavigationStack {
        StravaConnectionView()
            .environmentObject(StravaAuthManager())
    }
    .preferredColorScheme(.dark)
}
