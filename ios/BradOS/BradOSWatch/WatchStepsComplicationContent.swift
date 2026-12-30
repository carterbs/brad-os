import Foundation

enum WatchStepsComplicationPhase: Equatable, Sendable {
    case morning
    case afternoon
    case evening

    static func at(_ date: Date, calendar: Calendar) -> WatchStepsComplicationPhase {
        let hour = calendar.component(.hour, from: date)
        if hour < 12 { return .morning }
        if hour < 18 { return .afternoon }
        return .evening
    }
}

struct WatchStepsComplicationContent: Equatable, Sendable {
    let localDate: String
    let phase: WatchStepsComplicationPhase
    let steps: Int?
    let formattedSteps: String?
    let goal: Int
    let usualStepsAtTime: Int?
    let recoveryPercent: Int?
    let recoveryText: String?
    let sleepMinutes: Int?
    let sleepText: String?
    let liftCompletion: WatchCompletionState
    let stretchCompletion: WatchCompletionState
    let goalText: String?

    var fillFraction: Double {
        guard let steps, goal > 0 else { return 0 }
        return min(1, max(0, Double(steps) / Double(goal)))
    }

    var usualFraction: Double? {
        guard let usualStepsAtTime, goal > 0 else { return nil }
        return min(1, max(0, Double(usualStepsAtTime) / Double(goal)))
    }

    var isGoalReached: Bool {
        guard let steps else { return false }
        return steps >= goal
    }
}

enum WatchStepsComplicationContentFactory {
    static func make(
        reading: WatchStepsReadingResult,
        glance: WatchDailyGlanceSnapshot?,
        date: Date,
        calendar: Calendar,
        locale: Locale
    ) -> WatchStepsComplicationContent {
        let localDate = WatchLocalDate.string(from: date, calendar: calendar) ?? ""
        let steps = reading.todaySteps
        let usual = reading.usualStepsAtTime
        let validGlance = glance?.matches(localDate: localDate) == true ? glance : nil
        let phase = WatchStepsComplicationPhase.at(date, calendar: calendar)
        let formattedSteps = steps.map { formatInteger($0, locale: locale) }
        let recoveryPercent = validGlance?.recoveryPercent
        let sleepMinutes = validGlance?.sleepMinutes
        let goal = WatchStepsComplicationPolicy.dailyStepGoal
        let remaining = steps.map { max(0, goal - $0) }
        let goalText = makeGoalText(
            steps: steps,
            remaining: remaining,
            goal: goal,
            locale: locale
        )
        let lift = validGlance?.liftCompletion ?? .unavailable
        let stretch = validGlance?.stretchCompletion ?? .unavailable
        return WatchStepsComplicationContent(
            localDate: localDate,
            phase: phase,
            steps: steps,
            formattedSteps: formattedSteps,
            goal: goal,
            usualStepsAtTime: usual,
            recoveryPercent: recoveryPercent,
            recoveryText: recoveryPercent.map { "\($0)%" },
            sleepMinutes: sleepMinutes,
            sleepText: sleepMinutes.flatMap { formatSleepDuration($0) },
            liftCompletion: lift,
            stretchCompletion: stretch,
            goalText: goalText
        )
    }

    static func preview(
        at date: Date,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> WatchStepsComplicationContent {
        let localDate = WatchLocalDate.string(from: date, calendar: calendar) ?? ""
        let reading = WatchStepsReadingResult(todaySteps: 2_418, usualStepsAtTime: 2_100)
        let glance = WatchDailyGlanceSnapshot(
            localDate: localDate,
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .completed,
            stretchCompletion: .notCompleted
        )
        return make(
            reading: reading,
            glance: glance,
            date: date,
            calendar: calendar,
            locale: locale
        )
    }

    static func unavailable(
        at date: Date,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> WatchStepsComplicationContent {
        make(
            reading: .unavailable,
            glance: nil,
            date: date,
            calendar: calendar,
            locale: locale
        )
    }

    private static func makeGoalText(
        steps: Int?,
        remaining: Int?,
        goal: Int,
        locale: Locale
    ) -> String? {
        guard let steps else { return nil }
        if steps >= goal { return "Goal reached" }
        guard let remaining else { return nil }
        return "\(formatInteger(remaining, locale: locale)) to goal"
    }
}

extension WatchStepsComplicationContent {
    var accessibilityLabel: String {
        var parts = [formattedSteps.map { "\($0) steps" } ?? "Steps unavailable"]
        switch phase {
        case .morning:
            if let recoveryPercent { parts.append("\(recoveryPercent) percent recovery") }
            if let sleepMinutes { parts.append(sleepAccessibility(sleepMinutes)) }
        case .afternoon:
            parts.append("Lift \(completionAccessibility(liftCompletion))")
            parts.append("Stretch \(completionAccessibility(stretchCompletion))")
        case .evening:
            if let goalText { parts.append(goalText) }
        }
        return parts.joined(separator: ". ") + "."
    }

    private func completionAccessibility(_ state: WatchCompletionState) -> String {
        switch state {
        case .completed: return "completed"
        case .notCompleted: return "not completed"
        case .unavailable: return "completion unavailable"
        }
    }
}

extension WatchStepsComplicationContentFactory {
    private static func formatInteger(_ value: Int, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        if formatter.groupingSize == 0 { formatter.groupingSize = 3 }
        formatter.maximumFractionDigits = 0
        formatter.minimumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    private static func formatSleepDuration(_ minutes: Int) -> String? {
        guard minutes > 0 else { return nil }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        if hours > 0 && remainingMinutes > 0 {
            return "\(hours)h \(remainingMinutes)m"
        }
        if hours > 0 { return "\(hours)h" }
        return "\(remainingMinutes)m"
    }
}

extension WatchStepsComplicationContent {
    private func sleepAccessibility(_ minutes: Int) -> String {
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        var parts: [String] = []
        if hours > 0 {
            parts.append("\(hours) \(hours == 1 ? "hour" : "hours")")
        }
        if remainingMinutes > 0 {
            parts.append("\(remainingMinutes) \(remainingMinutes == 1 ? "minute" : "minutes")")
        }
        return parts.joined(separator: " ") + " sleep"
    }
}
