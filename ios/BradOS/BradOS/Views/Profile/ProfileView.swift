import SwiftUI
import BradOSCore

/// User profile and settings view
struct ProfileView: View {
    @EnvironmentObject private var liftingLiveActivityCoordinator: LiftingLiveActivityCoordinator
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Spacing.space6) {
                    // Connections Section
                    connectionsSection

                    // Settings Section
                    settingsSection

                    // About Section
                    aboutSection
                }
                .padding(Theme.Spacing.space5)
            }
            .background(AppBackground().ignoresSafeArea())
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.hidden, for: .navigationBar)
            .task {
                await appState.vacationViewModel.load()
            }
        }
    }

    // MARK: - Connections Section

    @ViewBuilder
    private var connectionsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Connections")

            VStack(spacing: 0) {
                NavigationLink(destination: StravaConnectionView()) {
                    SettingsRow(
                        title: "Strava",
                        subtitle: "Sync cycling activities.",
                        iconName: "figure.outdoor.cycle",
                        iconColor: Theme.cycling
                    ) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.textTertiary)
                    }
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                Divider().background(Theme.divider)

                NavigationLink(destination: HealthSyncView()) {
                    SettingsRow(
                        title: "Health Sync",
                        subtitle: "Connect Apple Health and manage sync",
                        iconName: "arrow.triangle.2.circlepath",
                        iconColor: Theme.interactivePrimary
                    ) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.textTertiary)
                    }
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            }
            .stereoListGroup()
        }
    }

    // MARK: - Settings Section

    @ViewBuilder
    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Settings")

            VStack(spacing: 0) {
                SettingsRow(
                    title: "Show workout details on Lock Screen",
                    subtitle: "Exercise and target details in Live Activities",
                    iconName: "lock.display",
                    iconColor: Theme.interactivePrimary
                ) {
                    Toggle(
                        "Show workout details on Lock Screen",
                        isOn: Binding(
                            get: { liftingLiveActivityCoordinator.showsPrivateWorkoutDetails },
                            set: { showsDetails in
                                Task {
                                    await liftingLiveActivityCoordinator.setShowsPrivateWorkoutDetails(showsDetails)
                                }
                            }
                        )
                    )
                    .labelsHidden()
                    .accessibilityIdentifier("profile.liveActivityDetailsToggle")
                }

                Divider().background(Theme.strokeSubtle)

                NavigationLink(destination: VacationSettingsView(viewModel: appState.vacationViewModel)) {
                    SettingsRow(
                        title: "Vacation mode",
                        subtitle: vacationSummary,
                        iconName: "airplane",
                        iconColor: Theme.interactivePrimary
                    ) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.textTertiary)
                    }
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .accessibilityIdentifier("profile.vacationMode")

                Divider().background(Theme.strokeSubtle)

                NavigationLink(destination: BarcodeWalletView()) {
                    SettingsRow(
                        title: "Barcode Wallet",
                        subtitle: "Manage membership barcodes",
                        iconName: "barcode",
                        iconColor: Theme.interactivePrimary
                    ) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.textTertiary)
                    }
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                Divider()
                    .background(Theme.strokeSubtle)

                NavigationLink(destination: TextToSpeechView()) {
                    SettingsRow(
                        title: "Text to Speech",
                        subtitle: "Speak text aloud",
                        iconName: "waveform",
                        iconColor: Theme.interactiveSecondary
                    ) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.textTertiary)
                    }
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            }
            .stereoListGroup()

            NotificationSettingsView()
        }
    }

    // MARK: - About Section

    @ViewBuilder
    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "About")

            VStack(spacing: 0) {
                SettingsRow(
                    title: "Version",
                    subtitle: nil,
                    iconName: "info.circle.fill",
                    iconColor: Theme.textSecondary
                ) {
                    Text("1.0.0")
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }
            }
            .stereoListGroup()
        }
    }

    private var vacationSummary: String {
        let vacation = appState.vacationViewModel
        if vacation.isLoading && vacation.snapshot == nil {
            return "Loading..."
        }
        if vacation.snapshot == nil && vacation.error == nil {
            return "Loading..."
        }
        if vacation.isPolicyUnknown {
            return "Unavailable · refresh to verify"
        }
        let state = vacation.state
        let summary: String
        switch state.phase {
        case .off:
            summary = "Off"
        case .upcoming:
            if let window = state.upcomingWindow {
                summary = "Upcoming · \(window.formattedRange(planningTimeZone: state.planningTimeZone))"
            } else {
                summary = "Upcoming"
            }
        case .active:
            if let window = state.activeWindow {
                let lastDay = VacationDateText.format(window.lastAwayDate, template: "MMM d") ?? window.lastAwayDate
                summary = "Active · Last paused day \(lastDay)"
            } else {
                summary = "Active"
            }
        case .returned:
            summary = "Off"
        case .unknown:
            summary = "Unavailable"
        }
        return vacation.isShowingCachedSnapshot ? "\(summary) · Saved" : summary
    }
}

/// Row in settings list
struct SettingsRow<Accessory: View>: View {
    let title: String
    let subtitle: String?
    let iconName: String
    let iconColor: Color
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(spacing: Theme.Spacing.space4) {
            Image(systemName: iconName)
                .foregroundColor(iconColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)

                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }
            }

            Spacer()

            accessory()
        }
        .padding(Theme.Spacing.space4)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
    }
}

#Preview {
    ProfileView()
        .environmentObject(LiftingLiveActivityCoordinator(reconcileOnLaunch: false))
        .environmentObject(AppState())
        .preferredColorScheme(.light)
}
