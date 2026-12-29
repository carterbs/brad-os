import Foundation

enum HealthExplorerActivityReducer {
    static func trainingActivities(
        entries: [HealthTrainingEntry],
        window: HealthRangeWindow
    ) -> [HealthRecentActivity] {
        entries.compactMap { entry in
            guard entry.status == .completed,
                  window.current.contains(day: entry.date),
                  let date = activityDate(entry: entry, timeZone: window.timeZone) else {
                return nil
            }
            return HealthRecentActivity(
                id: "training-\(entry.id)",
                title: entry.name,
                kind: activityKind(entry.kind),
                date: date,
                durationSeconds: entry.minutes.map { Double($0) * 60 },
                sourceLabel: sourceLabel(entry.kind),
                provider: entry.kind == .lift ? "brados" : entry.kind == .ride ? "strava" : nil,
                canonicalID: entry.planId ?? entry.id
            )
        }
    }

    static func reconciledActivities(
        snapshot: HealthExplorerSnapshot
    ) -> [HealthRecentActivity] {
        let reconciled = HealthHistoryReconciliation.reconcile(
            legacy: snapshot.legacyActivities,
            imported: snapshot.workouts,
            timeZone: snapshot.window.timeZone
        )
        return reconciled.compactMap { activity in
            guard snapshot.window.current.contains(activity.date) else { return nil }
            return HealthRecentActivity(
                id: activity.id,
                title: activity.title,
                kind: activityKind(activity.activityType),
                date: activity.date,
                durationSeconds: activity.durationSeconds,
                sourceLabel: activity.sourceLabel,
                provider: activity.provider,
                canonicalID: activity.canonicalId,
                healthSampleID: activity.healthSampleId,
                isMatched: activity.isMatched,
                isAmbiguous: activity.isAmbiguous
            )
        }
    }

    static func merge(
        training: [HealthRecentActivity],
        reconciled: [HealthRecentActivity],
        timeZone: TimeZone
    ) -> (confirmed: [HealthRecentActivity], uncertain: [HealthRecentActivity]) {
        let normalizedTrainingIdentities = Set(training.map { normalizedIdentity($0.canonicalID ?? $0.id) })
        let trainingDayKinds = Set(training.map {
            "\($0.kind.rawValue)|\(dayKey($0.date, timeZone: timeZone))"
        })
        var confirmed = training
        var uncertain: [HealthRecentActivity] = []
        for activity in reconciled {
            let identity = normalizedIdentity(activity.canonicalID ?? activity.id)
            let dayKind = "\(activity.kind.rawValue)|\(dayKey(activity.date, timeZone: timeZone))"
            let represented = normalizedTrainingIdentities.contains(identity)
                || (activity.provider != nil && trainingDayKinds.contains(dayKind))
            if activity.isAmbiguous {
                if !represented { uncertain.append(activity) }
                continue
            }
            if represented {
                enrichDuration(of: activity, identity: identity, in: &confirmed, timeZone: timeZone)
                continue
            }
            confirmed.append(activity)
        }
        return (
            confirmed.sorted { sortDescending($0, $1) },
            uncertain.sorted { sortDescending($0, $1) }
        )
    }

    static func breakdown(
        activities: [HealthRecentActivity]
    ) -> [HealthActivityBreakdownItem] {
        var durationByKind: [HealthActivityKind: Double] = [:]
        var countByKind: [HealthActivityKind: Int] = [:]
        for activity in activities {
            countByKind[activity.kind, default: 0] += 1
            durationByKind[activity.kind, default: 0] += activity.durationSeconds ?? 0
        }
        return HealthActivityKind.allCases.compactMap { kind in
            guard let count = countByKind[kind], count > 0 else { return nil }
            return HealthActivityBreakdownItem(
                kind: kind,
                durationSeconds: durationByKind[kind] ?? 0,
                activityCount: count
            )
        }
    }

    static func totalDuration(_ activities: [HealthRecentActivity]) -> Double {
        activities.reduce(0) { $0 + ($1.durationSeconds ?? 0) }
    }

    static func activityKind(_ type: WorkoutActivityType) -> HealthActivityKind {
        switch type {
        case .walking: return .walking
        case .hiking: return .hiking
        case .running: return .running
        case .cycling: return .cycling
        case .swimming: return .swimming
        case .strength: return .lifting
        case .yoga: return .yoga
        case .other: return .other
        }
    }

    static func activityKind(_ kind: HealthTrainingKind) -> HealthActivityKind {
        switch kind {
        case .lift: return .lifting
        case .ride: return .cycling
        case .stretch: return .stretching
        case .meditation: return .meditation
        }
    }

    static func normalizedIdentity(_ value: String) -> String {
        var result = value.lowercased()
        let prefixes = [
            "training-", "canonical-", "health-", "ride-", "lift-",
            "cycling-", "workout-", "stretch-", "meditation-",
        ]
        var changed = true
        while changed {
            changed = false
            for prefix in prefixes where result.hasPrefix(prefix) {
                result.removeFirst(prefix.count)
                changed = true
            }
        }
        return result
    }

    private static func enrichDuration(
        of activity: HealthRecentActivity,
        identity: String,
        in confirmed: inout [HealthRecentActivity],
        timeZone: TimeZone
    ) {
        guard let duration = activity.durationSeconds, duration > 0,
              let index = confirmed.firstIndex(where: { existing in
                  existing.durationSeconds == nil
                      && (normalizedIdentity(existing.canonicalID ?? existing.id) == identity
                          || (existing.kind == activity.kind
                              && dayKey(existing.date, timeZone: timeZone) == dayKey(activity.date, timeZone: timeZone)))
              }) else {
            return
        }
        let existing = confirmed[index]
        confirmed[index] = HealthRecentActivity(
            id: existing.id,
            title: existing.title,
            kind: existing.kind,
            date: existing.date,
            durationSeconds: duration,
            sourceLabel: existing.sourceLabel,
            provider: existing.provider,
            canonicalID: existing.canonicalID,
            healthSampleID: existing.healthSampleID,
            isMatched: existing.isMatched,
            isAmbiguous: existing.isAmbiguous
        )
    }

    private static func activityDate(
        entry: HealthTrainingEntry,
        timeZone: TimeZone
    ) -> Date? {
        if let time = entry.time { return time }
        return HealthHistoryDates.parseDay(entry.date, timeZone: timeZone)
    }

    private static func sourceLabel(_ kind: HealthTrainingKind) -> String {
        switch kind {
        case .lift: return "BradOS"
        case .ride: return "Strava"
        case .stretch: return "BradOS stretching"
        case .meditation: return "BradOS meditation"
        }
    }

    private static func sortDescending(
        _ lhs: HealthRecentActivity,
        _ rhs: HealthRecentActivity
    ) -> Bool {
        if lhs.date != rhs.date { return lhs.date > rhs.date }
        return lhs.id < rhs.id
    }

    private static func dayKey(_ date: Date, timeZone: TimeZone) -> String {
        HealthHistoryDates.dayString(from: date, timeZone: timeZone)
    }
}
