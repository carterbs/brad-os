import Foundation
import BradOSCore

enum VacationCopy {
    static let conflictMessage = "Vacation changed on another device. Review the latest dates before saving."
    static let unavailableMutationMessage = "Can’t save vacation changes right now. Your saved vacation is unchanged."

    static func scopeSummary(training: Bool, meals: Bool) -> String {
        switch (training, meals) {
        case (true, true): return "Training and meal planning paused"
        case (true, false): return "Scheduled training paused"
        case (false, true): return "Meal planning paused"
        case (false, false): return "No scopes selected"
        }
    }

    static func returnSummary(training: Bool, meals: Bool, returnDate: String) -> String? {
        switch (training, meals) {
        case (true, true): return "Regular plans resume \(returnDate)."
        case (true, false): return "Scheduled training resumes \(returnDate)."
        case (false, true): return "Meal planning resumes \(returnDate)."
        case (false, false): return nil
        }
    }

    static func bannerTitle(for phase: String) -> String? {
        switch phase {
        case "upcoming": return "Vacation planned"
        case "active": return "Vacation mode"
        case "returned": return "Vacation ended"
        default: return nil
        }
    }

    static func coverageDetail(status: String, unknownCount: Int) -> String {
        switch status {
        case "complete":
            return "Ride calendar coverage is complete."
        case "partial":
            if unknownCount == 0 { return "Ride calendar coverage is partial." }
            let noun = unknownCount == 1 ? "date is" : "dates are"
            return "Ride calendar coverage is partial. \(unknownCount) \(noun) unknown."
        case "unknown":
            return "Ride calendar coverage is unknown. Refresh Intervals.icu before relying on this preview."
        default:
            return "Ride calendar coverage is unavailable."
        }
    }

    static func staleStatus(verifiedAt: Date, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "Saved vacation · last verified \(formatter.string(from: verifiedAt))"
    }

    static func profileSummary(
        phase: VacationPhase,
        activeWindow: VacationWindow?,
        upcomingWindow: VacationWindow?,
        planningTimeZone: TimeZone,
        isShowingSaved: Bool
    ) -> String {
        let summary: String
        switch phase {
        case .active:
            if let window = activeWindow {
                let lastDay = VacationDateText.format(window.lastAwayDate, template: "MMM d") ?? window.lastAwayDate
                summary = "Active · Last paused day \(lastDay)"
            } else {
                summary = "Active"
            }
        case .upcoming:
            if let window = upcomingWindow {
                summary = "Upcoming · \(window.formattedRange(planningTimeZone: planningTimeZone.identifier))"
            } else {
                summary = "Upcoming"
            }
        case .off, .returned, .unknown:
            summary = "Off"
        }
        if isShowingSaved, phase == .active || phase == .upcoming {
            return "\(summary) · Saved"
        }
        return summary
    }
}

extension VacationWindow {
    var hasTrainingScope: Bool { scopes.contains(.training) }
    var hasMealsScope: Bool { scopes.contains(.meals) }

    func dateRange(planningTimeZone: String) -> VacationDateRange? {
        VacationDateRange(
            startDate: startDate,
            lastAwayDate: lastAwayDate,
            planningTimeZone: planningTimeZone
        )
    }

    func formattedRange(planningTimeZone: String, locale: Locale = .current) -> String {
        dateRange(planningTimeZone: planningTimeZone)?.formattedRange(locale: locale)
            ?? "\(startDate) – \(lastAwayDate)"
    }

    func formattedReturnDate(planningTimeZone: String, locale: Locale = .current) -> String? {
        dateRange(planningTimeZone: planningTimeZone)?.formattedReturnDate(locale: locale)
    }

    func scopeSummary() -> String {
        VacationCopy.scopeSummary(training: hasTrainingScope, meals: hasMealsScope)
    }

    func returnSummary(planningTimeZone: String, locale: Locale = .current) -> String? {
        guard let returnDate = formattedReturnDate(planningTimeZone: planningTimeZone, locale: locale) else {
            return nil
        }
        return VacationCopy.returnSummary(
            training: hasTrainingScope,
            meals: hasMealsScope,
            returnDate: returnDate
        )
    }
}

enum VacationDateText {
    static func format(_ date: String, template: String, locale: Locale = .current) -> String? {
        guard let parsed = VacationDates.date(from: date) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = .gmt
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: parsed)
    }

    static func weekdayNames(for indices: [Int], locale: Locale = .current) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = locale
        let symbols = formatter.shortWeekdaySymbols ?? []
        guard symbols.count == 7 else { return [] }
        let mondayFirst = Array(symbols.dropFirst()) + Array(symbols.prefix(1))
        return indices.compactMap { (0..<7).contains($0) ? mondayFirst[$0] : nil }
    }
}
