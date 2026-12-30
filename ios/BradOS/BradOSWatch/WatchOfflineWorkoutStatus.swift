import Foundation

enum WatchOfflineSyncPhase: Equatable, Sendable {
    case synced
    case syncedHealthPending
    case syncedHealthNotRecorded
    case savedLocally
    case syncPending
    case peerCustodyPendingServer
    case finishedSavedLocally
    case serverEffectsPending
    case needsReview
    case signInOnPhone
    case retryRequired
}

struct WatchOfflineSyncDisplay: Equatable, Sendable {
    let phase: WatchOfflineSyncPhase
    let headline: String
    let detail: String
    let pendingOperationCount: Int
    let canRetryServer: Bool
    let canRetryHealth: Bool
    let isWorkoutConfirmed: Bool
    let accessibilityText: String
}

enum WatchOfflineSyncDisplayBuilder {
    static func make(
        snapshot: OfflineWorkoutAttemptSnapshot?,
        healthEffect: WatchHealthEffectRecord?
    ) -> WatchOfflineSyncDisplay? {
        guard let snapshot else { return nil }
        let pendingIds = pendingOperationIds(in: snapshot)
        let healthDisplay = WatchHealthEffectDisplayBuilder.make(record: healthEffect)
        if let blocked = blockedDisplay(snapshot: snapshot, pendingIds: pendingIds) {
            return blocked
        }
        if snapshot.isFullySynced {
            return syncedDisplay(
                snapshot: snapshot,
                pendingCount: 0,
                healthEffect: healthEffect,
                healthDisplay: healthDisplay
            )
        }
        return pendingDisplay(
            snapshot: snapshot,
            pendingIds: pendingIds,
            healthDisplay: healthDisplay
        )
    }

    private static func pendingOperationIds(in snapshot: OfflineWorkoutAttemptSnapshot) -> [String] {
        snapshot.operations.compactMap { operation in
            snapshot.deliveries[operation.operationId]?.isServerConfirmed == true
                ? nil
                : operation.operationId
        }
    }

    private static func blockedDisplay(
        snapshot: OfflineWorkoutAttemptSnapshot,
        pendingIds: [String]
    ) -> WatchOfflineSyncDisplay? {
        let deliveries = pendingIds.compactMap { snapshot.deliveries[$0] }
        let failures = deliveries.compactMap(\.lastFailure)
        if !snapshot.unresolvedConflicts.isEmpty || deliveries.contains(where: { $0.state == .conflict }) {
            return makeDisplay(
                phase: .needsReview,
                headline: "Needs review",
                detail: "Resolve conflicting workout data",
                pendingCount: pendingIds.count,
                canRetryServer: false,
                canRetryHealth: false,
                isConfirmed: false
            )
        }
        if failures.contains(.authExpired) {
            return makeDisplay(
                phase: .signInOnPhone,
                headline: "Sign in on iPhone",
                detail: "Workout saved on Watch · Sync pending",
                pendingCount: pendingIds.count,
                canRetryServer: false,
                canRetryHealth: false,
                isConfirmed: false
            )
        }
        if isPermanentlyBlocked(deliveries: deliveries, failures: failures) {
            return makeDisplay(
                phase: .needsReview,
                headline: "Needs review",
                detail: "Sync blocked · Review required",
                pendingCount: pendingIds.count,
                canRetryServer: false,
                canRetryHealth: false,
                isConfirmed: false
            )
        }
        if failures.contains(.storage) || deliveries.contains(where: { $0.state == .blocked }) {
            return makeDisplay(
                phase: .retryRequired,
                headline: "Sync paused",
                detail: "Saved locally · Tap to retry",
                pendingCount: pendingIds.count,
                canRetryServer: true,
                canRetryHealth: false,
                isConfirmed: false
            )
        }
        return nil
    }

    private static func isPermanentlyBlocked(
        deliveries: [OfflineWorkoutDeliveryRecord],
        failures: [OfflineWorkoutTransportFailure]
    ) -> Bool {
        deliveries.contains { $0.state == .rejected }
            || failures.contains(.permanentValidation)
            || failures.contains(.conflict)
    }

    private static func syncedDisplay(
        snapshot: OfflineWorkoutAttemptSnapshot,
        pendingCount: Int,
        healthEffect: WatchHealthEffectRecord?,
        healthDisplay: WatchHealthEffectDisplay?
    ) -> WatchOfflineSyncDisplay {
        guard let healthEffect, let healthDisplay else {
            return makeDisplay(
                phase: .synced,
                headline: "Synced",
                detail: "Confirmed on server",
                pendingCount: pendingCount,
                canRetryServer: false,
                canRetryHealth: false,
                isConfirmed: true
            )
        }
        if healthEffect.stage == .completed {
            return makeDisplay(
                phase: .synced,
                headline: "Synced",
                detail: "Confirmed on server",
                pendingCount: pendingCount,
                canRetryServer: false,
                canRetryHealth: false,
                isConfirmed: true
            )
        }
        if healthDisplay.isPending {
            return makeDisplay(
                phase: .syncedHealthPending,
                headline: "Synced",
                detail: "Confirmed on server · Health recording pending",
                pendingCount: pendingCount,
                canRetryServer: false,
                canRetryHealth: healthDisplay.canRetry,
                isConfirmed: true
            )
        }
        return makeDisplay(
            phase: .syncedHealthNotRecorded,
            headline: "Synced",
            detail: "Confirmed on server · \(healthDisplay.detail)",
            pendingCount: pendingCount,
            canRetryServer: false,
            canRetryHealth: healthDisplay.canRetry,
            isConfirmed: true
        )
    }

    private static func pendingDisplay(
        snapshot: OfflineWorkoutAttemptSnapshot,
        pendingIds: [String],
        healthDisplay: WatchHealthEffectDisplay?
    ) -> WatchOfflineSyncDisplay {
        if snapshot.attempt.status == .needsReview {
            return makeDisplay(
                phase: .needsReview,
                headline: "Needs review",
                detail: "Resolve workout conflict",
                pendingCount: pendingIds.count,
                canRetryServer: false,
                canRetryHealth: healthDisplay?.canRetry ?? false,
                isConfirmed: false
            )
        }
        if snapshot.attempt.status == .superseded {
            return makeDisplay(
                phase: .needsReview,
                headline: "Superseded",
                detail: "Another attempt was selected",
                pendingCount: pendingIds.count,
                canRetryServer: false,
                canRetryHealth: false,
                isConfirmed: false
            )
        }
        let allPeerAccepted = allPendingHavePeerCustody(snapshot: snapshot, pendingIds: pendingIds)
        if snapshot.attempt.status == .completedLocally {
            return completedPendingDisplay(
                pendingIds: pendingIds,
                allPeerAccepted: allPeerAccepted,
                healthDisplay: healthDisplay
            )
        }
        return activePendingDisplay(
            pendingIds: pendingIds,
            allPeerAccepted: allPeerAccepted,
            healthDisplay: healthDisplay
        )
    }

    private static func allPendingHavePeerCustody(
        snapshot: OfflineWorkoutAttemptSnapshot,
        pendingIds: [String]
    ) -> Bool {
        guard !pendingIds.isEmpty else { return false }
        return pendingIds.allSatisfy { id in
            guard let delivery = snapshot.deliveries[id] else { return false }
            return delivery.state == .peerCustodyAccepted && delivery.peerAcknowledgement != nil
        }
    }

    private static func completedPendingDisplay(
        pendingIds: [String],
        allPeerAccepted: Bool,
        healthDisplay: WatchHealthEffectDisplay?
    ) -> WatchOfflineSyncDisplay {
        if pendingIds.isEmpty {
            return makeDisplay(
                phase: .serverEffectsPending,
                headline: "Workout finished",
                detail: "Waiting for server confirmation",
                pendingCount: 0,
                canRetryServer: true,
                canRetryHealth: healthDisplay?.canRetry ?? false,
                isConfirmed: false
            )
        }
        if allPeerAccepted {
            return makeDisplay(
                phase: .peerCustodyPendingServer,
                headline: "Workout finished",
                detail: "On iPhone · Sync pending",
                pendingCount: pendingIds.count,
                canRetryServer: true,
                canRetryHealth: healthDisplay?.canRetry ?? false,
                isConfirmed: false
            )
        }
        return makeDisplay(
            phase: .finishedSavedLocally,
            headline: "Workout finished",
            detail: "Saved on Watch · Sync pending",
            pendingCount: pendingIds.count,
            canRetryServer: true,
            canRetryHealth: healthDisplay?.canRetry ?? false,
            isConfirmed: false
        )
    }

    private static func activePendingDisplay(
        pendingIds: [String],
        allPeerAccepted: Bool,
        healthDisplay: WatchHealthEffectDisplay?
    ) -> WatchOfflineSyncDisplay {
        if pendingIds.isEmpty {
            return makeDisplay(
                phase: .savedLocally,
                headline: "Saved locally",
                detail: "All changes saved",
                pendingCount: 0,
                canRetryServer: false,
                canRetryHealth: healthDisplay?.canRetry ?? false,
                isConfirmed: false
            )
        }
        if allPeerAccepted {
            return makeDisplay(
                phase: .peerCustodyPendingServer,
                headline: "On iPhone",
                detail: "Saved on Watch · Sync pending",
                pendingCount: pendingIds.count,
                canRetryServer: true,
                canRetryHealth: healthDisplay?.canRetry ?? false,
                isConfirmed: false
            )
        }
        return makeDisplay(
            phase: .syncPending,
            headline: "Saved locally",
            detail: "Sync pending",
            pendingCount: pendingIds.count,
            canRetryServer: true,
            canRetryHealth: healthDisplay?.canRetry ?? false,
            isConfirmed: false
        )
    }

    private static func makeDisplay(
        phase: WatchOfflineSyncPhase,
        headline: String,
        detail: String,
        pendingCount: Int,
        canRetryServer: Bool = false,
        canRetryHealth: Bool = false,
        isConfirmed: Bool = false
    ) -> WatchOfflineSyncDisplay {
        WatchOfflineSyncDisplay(
            phase: phase,
            headline: headline,
            detail: detail,
            pendingOperationCount: pendingCount,
            canRetryServer: canRetryServer,
            canRetryHealth: canRetryHealth,
            isWorkoutConfirmed: isConfirmed,
            accessibilityText: "\(headline). \(detail)."
        )
    }
}

enum WatchOfflinePackageAvailability: Equatable, Sendable {
    case available
    case stale
    case unavailable
}

enum WatchOfflineScheduleAction: Equatable, Sendable {
    case start
    case confirmStaleStart
    case resume
    case viewPendingResult
    case viewSynced
    case blocked(String)
}

struct WatchOfflineScheduleEntry: Identifiable, Equatable, Sendable {
    var id: String { cached.package.workoutId }
    let cached: OfflineWorkoutCachedPackage
    let availability: WatchOfflinePackageAvailability
    let scheduledDateLabel: String
    let action: WatchOfflineScheduleAction
    let attempt: OfflineWorkoutAttemptSnapshot?
    let syncDisplay: WatchOfflineSyncDisplay?
    let isActiveAttempt: Bool
    let isPendingLocalResult: Bool
    let canStart: Bool
    let requiresStaleConfirmation: Bool
    let blockedReason: String?
}

enum WatchOfflineScheduleEmptyState {
    static let title = "Not downloaded for offline use"
    static let detail = "Connect to iPhone to save upcoming workouts"
}

enum WatchOfflineScheduleBuilder {
    static func build(
        packages: [OfflineWorkoutCachedPackage],
        attempts: [OfflineWorkoutAttemptSnapshot],
        healthEffects: [String: WatchHealthEffectRecord] = [:],
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> [WatchOfflineScheduleEntry] {
        let activeAttempt = attempts
            .filter { $0.attempt.status == .active }
            .sorted { $0.attempt.startedAt < $1.attempt.startedAt }
            .first
        let entries = packages.map { cached in
            makeEntry(
                cached: cached,
                attempts: attempts,
                activeAttempt: activeAttempt,
                healthEffects: healthEffects,
                now: now,
                calendar: calendar,
                locale: locale
            )
        }
        return entries.sorted(by: entryOrder)
    }

    private static func makeEntry(
        cached: OfflineWorkoutCachedPackage,
        attempts: [OfflineWorkoutAttemptSnapshot],
        activeAttempt: OfflineWorkoutAttemptSnapshot?,
        healthEffects: [String: WatchHealthEffectRecord],
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> WatchOfflineScheduleEntry {
        let package = cached.package
        let isValid = (try? package.validate()) != nil
        let availability = availability(isValid: isValid, cached: cached, now: now)
        let matchingAttempt = selectAttempt(
            for: package,
            from: attempts
        )
        let action = scheduleAction(
            isValid: isValid,
            availability: availability,
            attempt: matchingAttempt,
            activeAttempt: activeAttempt
        )
        let isActive = matchingAttempt?.attempt.status == .active
        let isPendingLocal = matchingAttempt.map { snapshot in
            snapshot.attempt.status == .completedLocally || snapshot.attempt.status == .needsReview
        } ?? false
        let healthEffect = matchingAttempt.flatMap { healthEffects[$0.attempt.attemptId] }
        let syncDisplay = WatchOfflineSyncDisplayBuilder.make(
            snapshot: matchingAttempt,
            healthEffect: healthEffect
        )
        return WatchOfflineScheduleEntry(
            cached: cached,
            availability: availability,
            scheduledDateLabel: dateLabel(
                package: package,
                now: now,
                calendar: calendar,
                locale: locale
            ),
            action: action,
            attempt: matchingAttempt,
            syncDisplay: syncDisplay,
            isActiveAttempt: isActive,
            isPendingLocalResult: isPendingLocal,
            canStart: action == .start || action == .confirmStaleStart,
            requiresStaleConfirmation: action == .confirmStaleStart,
            blockedReason: blockedReason(for: action)
        )
    }

    private static func availability(
        isValid: Bool,
        cached: OfflineWorkoutCachedPackage,
        now: Date
    ) -> WatchOfflinePackageAvailability {
        guard isValid else { return .unavailable }
        return cached.freshness(at: now) == .stale ? .stale : .available
    }

    private static func selectAttempt(
        for package: OfflineWorkoutPackage,
        from attempts: [OfflineWorkoutAttemptSnapshot]
    ) -> OfflineWorkoutAttemptSnapshot? {
        let candidates = attempts.filter { snapshot in
            snapshot.attempt.workoutId == package.workoutId
                && snapshot.attempt.scope == package.sourceScope
        }
        let prioritized = candidates.sorted { lhs, rhs in
            let leftRank = attemptRank(lhs.attempt.status)
            let rightRank = attemptRank(rhs.attempt.status)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.attempt.updatedAt > rhs.attempt.updatedAt
        }
        return prioritized.first
    }

    private static func attemptRank(_ status: OfflineWorkoutAttemptStatus) -> Int {
        switch status {
        case .active: return 0
        case .needsReview: return 1
        case .completedLocally: return 2
        case .completedSynced: return 3
        case .superseded: return 4
        }
    }

    private static func scheduleAction(
        isValid: Bool,
        availability: WatchOfflinePackageAvailability,
        attempt: OfflineWorkoutAttemptSnapshot?,
        activeAttempt: OfflineWorkoutAttemptSnapshot?
    ) -> WatchOfflineScheduleAction {
        if let attempt {
            switch attempt.attempt.status {
            case .completedLocally, .needsReview:
                return .viewPendingResult
            case .completedSynced:
                return .viewSynced
            case .superseded:
                return .blocked("Superseded by another attempt")
            case .active:
                return .resume
            }
        }
        // An active lift blocks new starts, but completed summaries remain readable.
        if activeAttempt != nil { return .blocked("Finish current workout first") }
        guard isValid else { return .blocked("Plan unavailable") }
        return availability == .stale ? .confirmStaleStart : .start
    }

    private static func blockedReason(for action: WatchOfflineScheduleAction) -> String? {
        if case .blocked(let reason) = action {
            return reason
        }
        return nil
    }

    private static func entryOrder(
        _ lhs: WatchOfflineScheduleEntry,
        _ rhs: WatchOfflineScheduleEntry
    ) -> Bool {
        let leftRank = entryRank(lhs)
        let rightRank = entryRank(rhs)
        if leftRank != rightRank {
            return leftRank < rightRank
        }
        if lhs.cached.package.scheduledLocalDate != rhs.cached.package.scheduledLocalDate {
            return lhs.cached.package.scheduledLocalDate < rhs.cached.package.scheduledLocalDate
        }
        return lhs.cached.package.packageId < rhs.cached.package.packageId
    }

    private static func entryRank(_ entry: WatchOfflineScheduleEntry) -> Int {
        if entry.isActiveAttempt { return 0 }
        if entry.isPendingLocalResult { return 1 }
        return 2
    }

    private static func dateLabel(
        package: OfflineWorkoutPackage,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String {
        guard let timeZone = TimeZone(identifier: package.scheduledTimeZone) else {
            return package.scheduledLocalDate
        }
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = timeZone
        localCalendar.locale = locale
        guard let scheduled = parseDate(
            package.scheduledLocalDate,
            calendar: localCalendar
        ) else {
            return package.scheduledLocalDate
        }
        let today = localCalendar.startOfDay(for: now)
        let scheduledDay = localCalendar.startOfDay(for: scheduled)
        if scheduledDay == today {
            return "Today"
        }
        if let tomorrow = localCalendar.date(byAdding: .day, value: 1, to: today),
           scheduledDay == localCalendar.startOfDay(for: tomorrow) {
            return "Tomorrow"
        }
        if let yesterday = localCalendar.date(byAdding: .day, value: -1, to: today),
           scheduledDay == localCalendar.startOfDay(for: yesterday) {
            return "Yesterday"
        }
        let formatter = DateFormatter()
        formatter.calendar = localCalendar
        formatter.timeZone = timeZone
        formatter.locale = locale
        formatter.dateFormat = "EEE, MMM d"
        return formatter.string(from: scheduled)
    }

    private static func parseDate(_ rawValue: String, calendar: Calendar) -> Date? {
        let parts = rawValue.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return calendar.date(from: components)
    }
}
