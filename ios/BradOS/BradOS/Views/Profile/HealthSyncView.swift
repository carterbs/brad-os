import SwiftUI
import BradOSCore

/// View for HealthKit sync controls, including the authenticated Apple Health history import.
struct HealthSyncView: View {
    @EnvironmentObject var syncService: HealthSyncBridge
    @EnvironmentObject var viewModel: HealthHistorySyncViewModel
    @State var syncingType: SyncType?
    @State var lastResult: String?
    @State var showResetConfirm = false
    @State var signInEmail = ""
    @State var signInPassword = ""
    @State var removalMode: RemovalMode?

    static let backfillResetMessage =
        "This will clear backfill flags so the next sync re-downloads " +
        "all historical HRV, RHR, and sleep data from HealthKit (up to 10 years)."

    static let historyDisclosure =
        "BradOS uploads 30-day daily step totals and logged walking minutes, " +
        "completed workouts, body-fat and lean-mass readings, Apple cardio fitness, " +
        "one-minute heart-rate recovery, and overnight respiratory rate and wrist temperature. " +
        "Routes, location, raw sensor streams, and arbitrary Health metadata are never uploaded. " +
        "Removing imported data deletes only BradOS copies; Apple Health source records stay intact."

    enum SyncType: String {
        case all = "All"
        case recovery = "Recovery"
        case weight = "Weight"
        case hrv = "HRV"
        case rhr = "RHR"
        case sleep = "Sleep"
    }

    enum RemovalMode: String, Identifiable {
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
}
