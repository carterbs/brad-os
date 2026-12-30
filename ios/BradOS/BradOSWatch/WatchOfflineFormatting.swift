import Foundation

enum WatchOfflineFormatting {
    static func weight(_ value: Double, unit: String?) -> String {
        let number: String
        if value.truncatingRemainder(dividingBy: 1) == 0 {
            number = String(Int(value))
        } else {
            number = String(format: "%.1f", value)
        }
        let unitLabel: String
        if let unit, !unit.isEmpty {
            unitLabel = unit
        } else {
            unitLabel = "lb"
        }
        return "\(number) \(unitLabel)"
    }

    static func actualSummary(
        _ set: OfflineWorkoutProjectedSet,
        exercise: OfflineWorkoutProjectedExercise?
    ) -> String {
        if set.status == .skipped {
            return "Skipped"
        }
        guard let reps = set.actualReps, let weight = set.actualWeight else {
            return "\(weight(set.targetWeight, unit: set.weightUnit ?? exercise?.weightUnit)) × \(set.targetReps)"
        }
        return "\(Self.weight(weight, unit: set.weightUnit ?? exercise?.weightUnit)) × \(reps)"
    }

    static func targetSummary(
        _ set: OfflineWorkoutProjectedSet,
        exercise: OfflineWorkoutProjectedExercise?
    ) -> String {
        "\(weight(set.targetWeight, unit: set.weightUnit ?? exercise?.weightUnit)) × \(set.targetReps)"
    }

    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func elapsed(from start: Date, to current: Date) -> String {
        duration(current.timeIntervalSince(start))
    }

    static func dateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func exerciseSummary(_ package: OfflineWorkoutPackage) -> String {
        let exercises = package.exercises.sorted { $0.order < $1.order }
        let totalSets = exercises.reduce(0) { $0 + $1.sets.count }
        guard let first = exercises.first else { return "Workout" }
        if exercises.count == 1 {
            return "\(first.name) · \(totalSets) sets"
        }
        return "\(first.name) +\(exercises.count - 1) · \(totalSets) sets"
    }

    static func warmupSummary(_ warmups: [OfflineWorkoutWarmupSet]) -> String? {
        guard !warmups.isEmpty else { return nil }
        let ordered = warmups.sorted { $0.warmupNumber < $1.warmupNumber }
        return ordered.map { warmup in
            "\(weight(warmup.targetWeight, unit: nil)) × \(warmup.targetReps)"
        }.joined(separator: " · ")
    }

    static func statusLabel(_ status: OfflineWorkoutSetStatus) -> String {
        switch status {
        case .pending: return "Pending"
        case .completed: return "Completed"
        case .skipped: return "Skipped"
        }
    }

    static func statusSymbol(_ status: OfflineWorkoutSetStatus) -> String {
        switch status {
        case .pending: return "circle"
        case .completed: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
        }
    }
}
