import Testing
import Foundation
@testable import BradOSCore

private func serverStatus(
    generation: Int = 5,
    enrolled: Bool = true,
    enabled: Bool = true
) -> HealthHistorySyncStatus {
    HealthHistorySyncStatus(
        schemaVersion: 1,
        configured: true,
        enrolled: enrolled,
        enabled: enabled,
        generation: generation,
        reportingTimeZone: "America/New_York",
        lastSuccessfulCommitAt: nil,
        deletionPending: false,
        disconnectedAt: nil,
        groups: [:]
    )
}

@Suite("HealthHistoryPresentation")
struct HealthHistoryPresentationTests {

    @Test("enabled server enrollment with clean local state requires preview and explicit take-over")
    func freshDeviceWithServerEnrollment() {
        let local = HealthHistorySyncState(accountUid: "owner")
        let mode = HealthHistoryPresentation.mode(local: local, server: serverStatus())
        #expect(mode == .freshDeviceTakeover)
        #expect(mode != .activeWriter)
    }

    @Test("setup mode remains when server is not actively enrolled")
    func setupState() {
        let local = HealthHistorySyncState(accountUid: "owner")
        #expect(
            HealthHistoryPresentation.mode(
                local: local,
                server: serverStatus(enrolled: false, enabled: false)
            ) == .setup
        )
        #expect(
            HealthHistoryPresentation.mode(
                local: local,
                server: serverStatus(enrolled: true, enabled: false)
            ) == .setup
        )
        #expect(HealthHistoryPresentation.mode(local: local, server: nil) == .setup)
    }

    @Test("active local writer and stale older phone are distinguished")
    func activeAndStaleWriter() {
        var active = HealthHistorySyncState(accountUid: "owner")
        active.enrolled = true
        active.enabled = true
        active.generation = 5
        #expect(
            HealthHistoryPresentation.mode(local: active, server: serverStatus(generation: 5))
                == .activeWriter
        )

        var older = active
        older.generation = 4
        #expect(
            HealthHistoryPresentation.mode(local: older, server: serverStatus(generation: 5))
                == .staleWriter
        )
        older.requiresReenrollment = true
        #expect(
            HealthHistoryPresentation.mode(local: older, server: serverStatus(generation: 4))
                == .staleWriter
        )
    }

    @Test("pending deletion stays actionable even when server generation is ahead")
    func deletionPendingMode() {
        var local = HealthHistorySyncState(accountUid: "owner")
        local.enrolled = true
        local.generation = 1
        local.deletionPending = true
        #expect(
            HealthHistoryPresentation.mode(local: local, server: serverStatus(generation: 2))
                == .deletionPending
        )
    }
}
