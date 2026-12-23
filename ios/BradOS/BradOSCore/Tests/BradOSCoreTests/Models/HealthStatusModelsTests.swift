import Testing
@testable import BradOSCore

@Suite("HealthStatusModels")
struct HealthStatusModelsTests {

    @Test("a failed or incomplete sync cannot delay the next foreground retry")
    func retryAfterFailedSync() {
        for failure in [HealthSyncOutcome.failed(.query), .failed(.history), .failed(.upload), .unavailable, .setupNeeded] {
            #expect(!HealthSyncReport(recovery: failure, weight: .upToDate).canAdvanceLastSync)
            #expect(!HealthSyncReport(recovery: .synced(count: 1), sleep: failure).canAdvanceLastSync)
        }
        #expect(!HealthSyncReport().canAdvanceLastSync)
        #expect(HealthSyncReport(recovery: .noVisibleSamples, weight: .upToDate).canAdvanceLastSync)
    }

    @Test("successful empty reads report no visible samples without an access verdict")
    func emptyReadIsNeutral() {
        let outcome = HealthSyncOutcome.successfulRead(sampleCount: 0, newEntryCount: 0)

        #expect(outcome == .noVisibleSamples)
        #expect(outcome.isProblem == false)
        #expect(outcome.statusText == "No visible samples")
        #expect(HealthDataSetupStatus.requestCompleted != .setupNeeded)
    }

    @Test("existing data with no new entries reports up to date")
    func existingDataIsUpToDate() {
        let outcome = HealthSyncOutcome.successfulRead(sampleCount: 4, newEntryCount: 0)

        #expect(outcome == .upToDate)
        #expect(outcome.isProblem == false)
    }

    @Test("partial sync report retains empty and successful metric outcomes")
    func partialReport() {
        let report = HealthSyncReport(
            recovery: .noVisibleSamples,
            weight: .synced(count: 2),
            hrv: .upToDate,
            rhr: .noVisibleSamples,
            sleep: .synced(count: 1)
        )

        #expect(report.hasProblems == false)
        #expect(report.outcome(for: .weight) == .synced(count: 2))
        #expect(report.outcome(for: .rhr) == .noVisibleSamples)
        #expect(report.summary.contains("Recovery: No visible samples"))
        #expect(report.summary.contains("Weight: Synced 2 new entries"))
        #expect(report.summary.contains("RHR: No visible samples"))
    }

    @Test("successful metrics remain visible beside a failed metric")
    func mixedFailureReport() {
        let report = HealthSyncReport(
            weight: .synced(count: 1),
            hrv: .failed(.upload),
            rhr: .noVisibleSamples
        )

        #expect(report.hasProblems)
        #expect(report.outcome(for: .weight) == .synced(count: 1))
        #expect(report.localIssue(for: .hrv) == "HRV sync: Upload failed")
        #expect(report.localIssue(for: .rhr) == nil)
    }

    @Test("unavailability and setup-needed are distinct observable states")
    func setupAndAvailabilityStates() {
        let unavailable = HealthSyncReport(hrv: .unavailable)
        let setupNeeded = HealthSyncReport(hrv: .setupNeeded)

        #expect(unavailable.localIssue(for: .hrv) == "HRV sync: Health data is unavailable on this device")
        #expect(setupNeeded.localIssue(for: .hrv) == "HRV sync: Health access setup is needed")
        #expect(setupNeeded.localIssue(for: .hrv, setupStatus: .requestCompleted) == nil)
        #expect(HealthDataSetupStatus.unavailable != HealthDataSetupStatus.setupNeeded)
    }

    @Test("query history and upload failures keep distinct messages")
    func failureStages() {
        #expect(HealthSyncOutcome.failed(.query).statusText == "Health data query failed")
        #expect(HealthSyncOutcome.failed(.history).statusText == "Existing history could not be loaded")
        #expect(HealthSyncOutcome.failed(.upload).statusText == "Upload failed")
    }
}
