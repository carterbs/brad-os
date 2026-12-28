import Foundation

// MARK: - HRVHistoryEntry Mock Data

public extension HRVHistoryEntry {
    static let mockEntries: [HRVHistoryEntry] = {
        let today = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return (0..<30).map { dayOffset in
            let date = Calendar.current.date(byAdding: .day, value: -dayOffset, to: today) ?? today
            return HRVHistoryEntry(
                id: "hrv-\(dayOffset)",
                date: formatter.string(from: date),
                avgMs: 35.0 + Double(dayOffset % 10) - 5.0
            )
        }
    }()
}

// MARK: - RHRHistoryEntry Mock Data

public extension RHRHistoryEntry {
    static let mockEntries: [RHRHistoryEntry] = {
        let today = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return (0..<30).map { dayOffset in
            let date = Calendar.current.date(byAdding: .day, value: -dayOffset, to: today) ?? today
            return RHRHistoryEntry(
                id: "rhr-\(dayOffset)",
                date: formatter.string(from: date),
                avgBpm: 58.0 + Double(dayOffset % 6) - 3.0
            )
        }
    }()
}

// MARK: - SleepHistoryEntry Mock Data

public extension SleepHistoryEntry {
    static let mockEntries: [SleepHistoryEntry] = {
        let today = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return (0..<30).map { dayOffset in
            let date = Calendar.current.date(byAdding: .day, value: -dayOffset, to: today) ?? today
            let totalMinutes = 420 + (dayOffset % 5) * 10 - 20
            let deepMinutes = totalMinutes / 5
            let coreMinutes = totalMinutes / 2
            let remMinutes = totalMinutes / 4
            let awakeMinutes = 15
            let inBedMinutes = totalMinutes + awakeMinutes
            let efficiency = Double(totalMinutes) / Double(inBedMinutes) * 100
            return SleepHistoryEntry(
                id: "sleep-\(dayOffset)",
                date: formatter.string(from: date),
                totalSleepMinutes: totalMinutes,
                coreMinutes: coreMinutes,
                deepMinutes: deepMinutes,
                remMinutes: remMinutes,
                awakeMinutes: awakeMinutes,
                sleepEfficiency: efficiency
            )
        }
    }()
}

// MARK: - Apple Health history synthetic fixture data

public extension DailyMovementRecord {
    static let mockEntries: [DailyMovementRecord] = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let today = Date()
        return (0..<30).map { offset in
            let date = Calendar.current.date(byAdding: .day, value: -offset, to: today) ?? today
            return DailyMovementRecord(
                date: formatter.string(from: date),
                reportingTimeZone: TimeZone.current.identifier,
                steps: offset == 5 ? nil : 8000 + (offset % 7) * 450,
                walkingMinutes: offset == 5 ? nil : Double(20 + (offset % 4) * 8),
                coverage: offset == 5 ? .none : .full,
                reducerVersion: "health-history-v1",
                computedAt: ISO8601DateFormatter().string(from: today)
            )
        }
    }()
}

public extension ImportedWorkoutRecord {
    static let mockEntries: [ImportedWorkoutRecord] = {
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func make(
            id: String,
            type: WorkoutActivityType,
            startOffset: TimeInterval,
            duration: TimeInterval,
            distance: Double?,
            canonical: CanonicalMatch? = nil
        ) -> ImportedWorkoutRecord {
            let start = now.addingTimeInterval(startOffset)
            let end = start.addingTimeInterval(duration)
            return ImportedWorkoutRecord(
                sampleId: id,
                activityType: type,
                startAt: formatter.string(from: start),
                endAt: formatter.string(from: end),
                durationSeconds: duration,
                distanceMeters: distance,
                environment: .outdoor,
                sourceBundle: "com.apple.health",
                sourceName: "Apple Watch",
                externalId: nil,
                canonicalMatch: canonical,
                reducerVersion: "health-history-v1",
                computedAt: formatter.string(from: now)
            )
        }
        return [
            make(id: "123e4567-e89b-42d3-a456-426614174010", type: .walking, startOffset: -86400, duration: 1800, distance: 2400),
            make(id: "123e4567-e89b-42d3-a456-426614174011", type: .hiking, startOffset: -172800, duration: 5400, distance: 6200),
            make(
                id: "123e4567-e89b-42d3-a456-426614174012",
                type: .cycling,
                startOffset: -259200,
                duration: 3600,
                distance: 30000,
                canonical: CanonicalMatch(
                    provider: "strava",
                    canonicalId: "cycling-synthetic",
                    canonicalType: "ride",
                    confidence: "high"
                )
            ),
            make(id: "123e4567-e89b-42d3-a456-426614174013", type: .strength, startOffset: -345600, duration: 2700, distance: nil),
        ]
    }()
}

public extension DiscreteMeasurementRecord {
    static let mockEntries: [DiscreteMeasurementRecord] = {
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            DiscreteMeasurementRecord(
                recordType: .bodyFatPercentage,
                sampleId: "123e4567-e89b-42d3-a456-426614174020",
                startAt: formatter.string(from: now.addingTimeInterval(-86400 * 2)),
                endAt: formatter.string(from: now.addingTimeInterval(-86400 * 2)),
                sourceName: "Smart Scale",
                sourceBundle: nil,
                fatPercentagePoints: 18.4,
                context: MeasurementContext(derived: false),
                computedAt: formatter.string(from: now)
            ),
            DiscreteMeasurementRecord(
                recordType: .leanBodyMassKg,
                sampleId: "123e4567-e89b-42d3-a456-426614174021",
                startAt: formatter.string(from: now.addingTimeInterval(-86400 * 2)),
                endAt: formatter.string(from: now.addingTimeInterval(-86400 * 2)),
                sourceName: "Smart Scale",
                sourceBundle: nil,
                leanMassKg: 64.2,
                context: MeasurementContext(derived: true, pairedWeightSampleId: "weight-synthetic"),
                computedAt: formatter.string(from: now)
            ),
            DiscreteMeasurementRecord(
                recordType: .vo2Max,
                sampleId: "123e4567-e89b-42d3-a456-426614174022",
                startAt: formatter.string(from: now.addingTimeInterval(-86400 * 3)),
                endAt: formatter.string(from: now.addingTimeInterval(-86400 * 3)),
                sourceName: "Apple Watch",
                sourceBundle: "com.apple.health",
                vo2MaxMlKgMin: 43.2,
                context: MeasurementContext(vo2MaxMethod: "Watch Exercise"),
                computedAt: formatter.string(from: now)
            ),
            DiscreteMeasurementRecord(
                recordType: .heartRateRecoveryOneMinute,
                sampleId: "123e4567-e89b-42d3-a456-426614174023",
                startAt: formatter.string(from: now.addingTimeInterval(-86400 * 3)),
                endAt: formatter.string(from: now.addingTimeInterval(-86400 * 3)),
                sourceName: "Apple Watch",
                sourceBundle: "com.apple.health",
                heartRateRecoveryBpm: 24,
                context: MeasurementContext(workoutSampleId: "123e4567-e89b-42d3-a456-426614174013"),
                computedAt: formatter.string(from: now)
            ),
        ]
    }()
}

public extension OvernightVitalsRecord {
    static let mockEntries: [OvernightVitalsRecord] = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let today = Date()
        return (0..<14).map { offset in
            let wake = Calendar.current.date(byAdding: .day, value: -offset, to: today) ?? today
            return OvernightVitalsRecord(
                wakeDate: formatter.string(from: wake),
                reportingTimeZone: TimeZone.current.identifier,
                sleepStartAt: ISO8601DateFormatter().string(from: wake.addingTimeInterval(-8 * 3600)),
                sleepEndAt: ISO8601DateFormatter().string(from: wake),
                respiratoryRateMedianBreathsPerMin: offset == 2 ? nil : 14.2 + Double(offset % 3) * 0.4,
                respiratoryRateSampleCount: offset == 2 ? nil : 28,
                wristTemperatureCelsius: offset == 2 ? nil : 35.7 + Double(offset % 4) * 0.05,
                sourceName: "Apple Watch",
                sourceBundle: "com.apple.health",
                wristTemperatureDeviceRevision: "watch-synthetic",
                reducerVersion: "health-history-v1",
                computedAt: ISO8601DateFormatter().string(from: wake)
            )
        }
    }()
}

public extension LegacyActivityProjection {
    static let mockEntries: [LegacyActivityProjection] = {
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            LegacyActivityProjection(
                id: "cycling-synthetic",
                kind: "ride",
                provider: "strava",
                name: "Cycling (Threshold)",
                startAt: formatter.string(from: now.addingTimeInterval(-259200)),
                endAt: formatter.string(from: now.addingTimeInterval(-259200 + 3600)),
                durationMinutes: 60,
                distanceMeters: 30000,
                stravaId: 12345,
                sourceIdentities: ["strava": "12345"]
            ),
            LegacyActivityProjection(
                id: "workout-synthetic",
                kind: "lift",
                provider: "brados",
                name: "Push Day",
                startAt: formatter.string(from: now.addingTimeInterval(-345600 + 2700)),
                endAt: nil,
                durationMinutes: nil,
                distanceMeters: nil,
                stravaId: nil,
                sourceIdentities: nil
            ),
        ]
    }()
}
