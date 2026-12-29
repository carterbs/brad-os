import Foundation
import BradOSCore

extension SyntheticFixtureStore {
    static func historyFixtureResponse(
        method: String,
        path: String,
        request: URLRequest
    ) throws -> (any Encodable)? {
        switch (method, path) {
        case ("GET", "/health-sync/weight"):
            return (0..<15).map { index in
                let day = Calendar.current.date(byAdding: .day, value: -2 * index, to: Date()) ?? Date()
                return WeightHistoryEntry(
                    id: "synthetic-weight-\(index)",
                    date: HealthHistoryDates.dayString(from: day, timeZone: .current),
                    weightLbs: 175 + Double(index % 4) * 0.4 + Double(index) * 0.2
                )
            }
        case ("GET", "/health-sync/history/v1/status"):
            return historyStatus()
        case ("GET", "/health-sync/history/v1/daily-movement"):
            return HealthHistoryPage(items: DailyMovementRecord.mockEntries, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/workouts"):
            return HealthHistoryPage(items: ImportedWorkoutRecord.mockEntries, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/measurements"):
            let type = queryValue("recordType", request: request)
                .flatMap(DiscreteMeasurementType.init(rawValue:))
            let items = DiscreteMeasurementRecord.mockEntries.filter {
                type == nil || $0.recordType == type
            }
            return HealthHistoryPage(items: items, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/overnight-vitals"):
            return HealthHistoryPage(items: OvernightVitalsRecord.mockEntries, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/legacy-activities"):
            return LegacyActivitiesResponse(
                legacyOwnerConfigured: true,
                activities: LegacyActivityProjection.mockEntries
            )
        case ("POST", "/health-sync/history/v1/enroll"):
            return HealthHistoryEnrollment(
                generation: 1,
                reportingTimeZone: TimeZone.current.identifier,
                enabled: true,
                enrolledAt: ISO8601DateFormatter().string(from: Date())
            )
        case ("POST", "/health-sync/history/v1/disconnect"):
            return historyStatus(enabled: false)
        case ("DELETE", "/health-sync/history/v1/data"):
            return HealthHistoryDeleteResult(
                deleted: 0,
                deletionPending: false,
                status: historyStatus(enabled: false)
            )
        default:
            return nil
        }
    }

    private static func queryValue(_ name: String, request: URLRequest) -> String? {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return nil
        }
        return components.queryItems?.first(where: { $0.name == name })?.value
    }

    private static func historyStatus(enabled: Bool = true) -> HealthHistorySyncStatus {
        let today = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let end = formatter.string(from: today)
        let start = formatter.string(
            from: Calendar.current.date(byAdding: .day, value: -29, to: today) ?? today
        )
        let commit = ISO8601DateFormatter().string(from: today.addingTimeInterval(-3600))
        var groups: [String: SyncGroupState] = [:]
        for group in HealthHistoryGroup.allCases {
            groups[group.rawValue] = SyncGroupState(
                group: group,
                availability: group == .dailyMovement || group == .workouts ? .full : .partial,
                coverageStart: start,
                coverageEnd: end,
                lastSuccessfulCommitAt: commit,
                reducerVersion: "health-history-v1",
                progress: "1 windows"
            )
        }
        return HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: enabled,
            generation: 1,
            reportingTimeZone: TimeZone.current.identifier,
            lastSuccessfulCommitAt: commit,
            deletionPending: false,
            disconnectedAt: enabled ? nil : commit,
            groups: groups
        )
    }
}
