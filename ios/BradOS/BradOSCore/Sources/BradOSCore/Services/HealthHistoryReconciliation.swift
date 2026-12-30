import Foundation

public enum HealthHistoryReconciliation {
    private static let rideTolerance: TimeInterval = 10 * 60

    public static func reconcile(
        legacy: [LegacyActivityProjection],
        imported: [ImportedWorkoutRecord],
        timeZone: TimeZone
    ) -> [ReconciledActivity] {
        reconcile(legacy: legacy, imported: imported, timeZone: timeZone, checkCancellation: {})
    }

    static func reconcileCancellable(
        legacy: [LegacyActivityProjection],
        imported: [ImportedWorkoutRecord],
        timeZone: TimeZone
    ) throws -> [ReconciledActivity] {
        try reconcile(legacy: legacy, imported: imported, timeZone: timeZone, checkCancellation: Task.checkCancellation)
    }

    private struct ActivityTimes {
        let start: Date?
        let end: Date?

        init(legacy: LegacyActivityProjection) {
            let start = HealthHistoryDates.parseInstant(legacy.startAt)
            self.start = start
            if legacy.kind == "ride" {
                end = legacy.endAt.flatMap(HealthHistoryDates.parseInstant)
                    ?? start?.addingTimeInterval(Double(legacy.durationMinutes ?? 0) * 60)
            } else {
                end = nil
            }
        }

        init(imported: ImportedWorkoutRecord) {
            start = HealthHistoryDates.parseInstant(imported.startAt)
            switch imported.activityType {
            case .strength, .cycling:
                end = HealthHistoryDates.parseInstant(imported.endAt)
            default:
                end = nil
            }
        }
    }

    // A ride can match across midnight, or start much earlier and still overlap.
    // Use the longest actual interval as a conservative search bound. Exact
    // comparison below still determines which nearby rides can match.
    private struct RideIndex {
        struct Entry {
            let index: Int
            let lower: Date
        }

        var entries: [Entry] = []
        var longestSpan: TimeInterval = 0

        mutating func add(index: Int, start: Date, end: Date) {
            entries.append(Entry(index: index, lower: min(start, end)))
            longestSpan = max(longestSpan, abs(end.timeIntervalSince(start)))
        }

        func candidates(start: Date, end: Date) -> ArraySlice<Entry> {
            let lower = min(start, end).addingTimeInterval(-rideTolerance - longestSpan)
            let upper = max(start, end).addingTimeInterval(rideTolerance)
            let first = firstIndex { $0.lower >= lower }
            let limit = firstIndex { $0.lower > upper }
            return entries[first..<limit]
        }

        private func firstIndex(where included: (Entry) -> Bool) -> Int {
            var low = entries.startIndex
            var high = entries.endIndex
            while low < high {
                let middle = low + (high - low) / 2
                if included(entries[middle]) { high = middle } else { low = middle + 1 }
            }
            return low
        }
    }

    private struct Matches {
        var legacy = Set<Int>()
        var imported = Set<Int>()
        var output: [ReconciledActivity] = []
    }

    private struct Candidate {
        let legacy: Int
        let imported: Int
        let signals: Int
    }

    private struct Candidates {
        var imported: [Int: [Candidate]] = [:]
        var legacy: [Int: [Candidate]] = [:]

        mutating func record(_ candidate: Candidate) {
            imported[candidate.imported, default: []].append(candidate)
            legacy[candidate.legacy, default: []].append(candidate)
        }
    }

    private static func reconcile(
        legacy: [LegacyActivityProjection],
        imported: [ImportedWorkoutRecord],
        timeZone: TimeZone,
        checkCancellation: () throws -> Void
    ) rethrows -> [ReconciledActivity] {
        try checkCancellation()
        let legacyTimes = try legacy.map {
            try checkCancellation()
            return ActivityTimes(legacy: $0)
        }
        let importedTimes = try imported.map {
            try checkCancellation()
            return ActivityTimes(imported: $0)
        }
        let records = Records(
            legacy: legacy, imported: imported, legacyTimes: legacyTimes, importedTimes: importedTimes
        )
        var matches = try records.identityMatches(checkCancellation: checkCancellation)
        let candidates = try records.fallbackCandidates(
            excluding: matches, timeZone: timeZone, checkCancellation: checkCancellation
        )
        // Only mutual singletons merge. Any remaining record with a candidate is ambiguous.
        for options in candidates.legacy.values {
            try checkCancellation()
            guard options.count == 1, let candidate = options.first,
                  candidates.imported[candidate.imported]?.count == 1 else { continue }
            records.match(
                legacyIndex: candidate.legacy,
                importedIndex: candidate.imported,
                confidence: candidate.signals >= 3 ? "high" : "medium",
                into: &matches
            )
        }
        try records.appendUnmatched(to: &matches, candidates: candidates, checkCancellation: checkCancellation)
        try checkCancellation()
        return try matches.output.sorted { lhs, rhs in
            try checkCancellation()
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id < rhs.id
        }
    }

    private struct Records {
        let legacy: [LegacyActivityProjection]
        let imported: [ImportedWorkoutRecord]
        let legacyTimes: [ActivityTimes]
        let importedTimes: [ActivityTimes]

        func match(legacyIndex: Int, importedIndex: Int, confidence: String, into matches: inout Matches) {
            matches.legacy.insert(legacyIndex)
            matches.imported.insert(importedIndex)
            let date = legacyTimes[legacyIndex].start ?? importedTimes[importedIndex].start ?? Date(timeIntervalSince1970: 0)
            matches.output.append(
                matchedActivity(
                    legacy: legacy[legacyIndex], imported: imported[importedIndex], date: date, confidence: confidence
                )
            )
        }

        func identityMatches(checkCancellation: () throws -> Void) rethrows -> Matches {
            var matches = Matches()
            var legacyByID: [String: Int] = [:]
            var externalIDs: [String: Set<Int>] = [:]
            for (index, item) in legacy.enumerated() {
                try checkCancellation()
                legacyByID[item.id] = index
                guard item.kind == "ride" else { continue }
                if let strava = item.stravaId { externalIDs[String(strava), default: []].insert(index) }
                if let identities = item.sourceIdentities {
                    for value in identities.values { externalIDs[value, default: []].insert(index) }
                }
            }

            // Canonical identity takes precedence over external IDs and timing.
            for (index, workout) in imported.enumerated() {
                try checkCancellation()
                guard let identity = workout.canonicalMatch,
                      let legacyIndex = legacyByID[identity.canonicalId] else { continue }
                let item = legacy[legacyIndex]
                guard identity.provider == item.provider
                    || (identity.provider == "brados" && item.kind == "lift")
                    || (identity.provider == "strava" && item.kind == "ride") else { continue }
                match(legacyIndex: legacyIndex, importedIndex: index, confidence: identity.confidence, into: &matches)
            }
            for (index, workout) in imported.enumerated() {
                try checkCancellation()
                guard !matches.imported.contains(index), workout.activityType == .cycling,
                      let externalID = workout.externalId, !externalID.isEmpty,
                      let indices = externalIDs[externalID] else { continue }
                let remaining = indices.subtracting(matches.legacy)
                guard remaining.count == 1, let legacyIndex = remaining.first else { continue }
                match(legacyIndex: legacyIndex, importedIndex: index, confidence: "high", into: &matches)
            }
            return matches
        }

        func fallbackCandidates(
            excluding matches: Matches,
            timeZone: TimeZone,
            checkCancellation: () throws -> Void
        ) rethrows -> Candidates {
            let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
            var liftsByDay: [Date: [Int]] = [:]
            var rides = RideIndex()
            for (index, workout) in imported.enumerated() {
                try checkCancellation()
                guard !matches.imported.contains(index), let start = importedTimes[index].start,
                      let end = importedTimes[index].end else { continue }
                switch workout.activityType {
                case .strength:
                    liftsByDay[calendar.startOfDay(for: start), default: []].append(index)
                case .cycling:
                    rides.add(index: index, start: start, end: end)
                default:
                    continue
                }
            }
            try rides.entries.sort {
                try checkCancellation()
                return $0.lower < $1.lower
            }
            var candidates = Candidates()
            for (legacyIndex, item) in legacy.enumerated() {
                try checkCancellation()
                let times = legacyTimes[legacyIndex]
                guard !matches.legacy.contains(legacyIndex), let start = times.start else { continue }
                if item.kind == "ride" {
                    for ride in rides.candidates(start: start, end: times.end ?? start) {
                        try checkCancellation()
                        let signals = rideSignals(
                            legacy: item, imported: imported[ride.index],
                            legacyTimes: times, importedTimes: importedTimes[ride.index]
                        )
                        if signals >= 2 {
                            candidates.record(Candidate(legacy: legacyIndex, imported: ride.index, signals: signals))
                        }
                    }
                } else if item.kind == "lift" {
                    for index in liftsByDay[calendar.startOfDay(for: start)] ?? [] {
                        try checkCancellation()
                        guard let importedStart = importedTimes[index].start,
                              let importedEnd = importedTimes[index].end else { continue }
                        let signals = liftSignals(legacyStart: start, importedStart: importedStart, importedEnd: importedEnd)
                        if signals >= 2 {
                            candidates.record(Candidate(legacy: legacyIndex, imported: index, signals: signals))
                        }
                    }
                }
            }
            return candidates
        }

        func appendUnmatched(
            to matches: inout Matches,
            candidates: Candidates,
            checkCancellation: () throws -> Void
        ) rethrows {
            for (importedIndex, workout) in imported.enumerated() where !matches.imported.contains(importedIndex) {
                try checkCancellation()
                let date = importedTimes[importedIndex].start ?? Date(timeIntervalSince1970: 0)
                matches.output.append(
                    ReconciledActivity(
                        id: "health-\(workout.sampleId)",
                        date: date,
                        title: workout.activityType.title,
                        activityType: workout.activityType,
                        sourceLabel: workout.sourceName ?? "Apple Health",
                        provider: "healthkit",
                        canonicalId: nil,
                        healthSampleId: workout.sampleId,
                        durationSeconds: workout.durationSeconds,
                        distanceMeters: workout.distanceMeters,
                        environment: workout.environment,
                        isMatched: false,
                        matchConfidence: nil,
                        isAmbiguous: candidates.imported[importedIndex] != nil
                    )
                )
            }

            for (legacyIndex, item) in legacy.enumerated() where !matches.legacy.contains(legacyIndex) {
                try checkCancellation()
                let date = legacyTimes[legacyIndex].start ?? Date(timeIntervalSince1970: 0)
                let durationSeconds = item.durationMinutes.map { Double($0) * 60 }
                let type: WorkoutActivityType = item.kind == "lift" ? .strength : .cycling
                matches.output.append(
                    ReconciledActivity(
                        id: "legacy-\(item.id)",
                        date: date,
                        title: item.name,
                        activityType: type,
                        sourceLabel: item.kind == "lift" ? "BradOS" : "Strava",
                        provider: item.provider,
                        canonicalId: item.id,
                        healthSampleId: nil,
                        durationSeconds: durationSeconds,
                        distanceMeters: item.distanceMeters,
                        environment: .unknown,
                        isMatched: false,
                        matchConfidence: nil,
                        isAmbiguous: candidates.legacy[legacyIndex] != nil
                    )
                )
            }
        }
    }

    private static func matchedActivity(
        legacy: LegacyActivityProjection,
        imported: ImportedWorkoutRecord,
        date: Date,
        confidence: String
    ) -> ReconciledActivity {
        if legacy.kind == "lift" {
            return ReconciledActivity(
                id: "canonical-\(legacy.id)",
                date: date,
                title: legacy.name,
                activityType: .strength,
                sourceLabel: "BradOS",
                provider: "brados",
                canonicalId: legacy.id,
                healthSampleId: imported.sampleId,
                durationSeconds: imported.durationSeconds,
                distanceMeters: imported.distanceMeters,
                environment: imported.environment,
                isMatched: true,
                matchConfidence: confidence,
                isAmbiguous: false
            )
        }
        let legacyDuration = legacy.durationMinutes.map { Double($0) * 60 }
        return ReconciledActivity(
            id: "canonical-\(legacy.id)",
            date: date,
            title: legacy.name,
            activityType: .cycling,
            sourceLabel: "Strava",
            provider: "strava",
            canonicalId: legacy.id,
            healthSampleId: imported.sampleId,
            durationSeconds: legacyDuration ?? imported.durationSeconds,
            distanceMeters: legacy.distanceMeters ?? imported.distanceMeters,
            environment: imported.environment,
            isMatched: true,
            matchConfidence: confidence,
            isAmbiguous: false
        )
    }

    private static func rideSignals(
        legacy: LegacyActivityProjection,
        imported: ImportedWorkoutRecord,
        legacyTimes: ActivityTimes,
        importedTimes: ActivityTimes
    ) -> Int {
        guard let legacyStart = legacyTimes.start, let legacyEnd = legacyTimes.end,
              let importedStart = importedTimes.start, let importedEnd = importedTimes.end else { return 0 }
        let legacyDuration = legacy.durationMinutes.map { Double($0) * 60 }
        let tolerance = rideTolerance
        let overlap = min(legacyEnd, importedEnd).timeIntervalSince(max(legacyStart, importedStart)) > 0
        let startClose = abs(legacyStart.timeIntervalSince(importedStart)) <= tolerance
        let endClose = abs(legacyEnd.timeIntervalSince(importedEnd)) <= tolerance
        let timeSignal = overlap || startClose || endClose

        guard timeSignal else { return 0 }
        var durationSignal = false
        if let legacyDuration, legacyDuration > 0, imported.durationSeconds > 0 {
            let diff = abs(legacyDuration - imported.durationSeconds)
            let threshold = max(300, 0.15 * max(legacyDuration, imported.durationSeconds))
            durationSignal = diff <= threshold
        }
        var distanceSignal = false
        if let legacyDistance = legacy.distanceMeters,
           let importedDistance = imported.distanceMeters,
           legacyDistance > 0, importedDistance > 0 {
            let diff = abs(legacyDistance - importedDistance)
            let threshold = max(500, 0.15 * max(legacyDistance, importedDistance))
            distanceSignal = diff <= threshold
        }
        guard durationSignal || distanceSignal else { return 0 }
        return 1 + (durationSignal ? 1 : 0) + (distanceSignal ? 1 : 0)
    }

    private static func liftSignals(legacyStart: Date, importedStart: Date, importedEnd: Date) -> Int {
        let tolerance: TimeInterval = 30 * 60
        let closeEnd = abs(importedEnd.timeIntervalSince(legacyStart)) <= tolerance
        let closeStart = abs(importedStart.timeIntervalSince(legacyStart)) <= tolerance
        let contains = importedStart <= legacyStart && legacyStart <= importedEnd
        return closeEnd || closeStart || contains ? 2 : 0
    }
}
