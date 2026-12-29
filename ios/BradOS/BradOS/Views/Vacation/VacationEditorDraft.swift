import Foundation
import BradOSCore

enum VacationEditorMode: Equatable {
    case create
    case edit(window: VacationWindow, isActive: Bool)
    case endEarly(window: VacationWindow)
}

struct VacationEditorDraft: Equatable {
    var startDate: String
    var lastAwayDate: String
    var trainingScope: Bool
    var mealsScope: Bool
    var resumeToday: Bool
    var locale: Locale = .current

    init(mode: VacationEditorMode, planningDate: String, locale: Locale = .current) {
        self.locale = locale
        switch mode {
        case .create:
            startDate = planningDate
            lastAwayDate = planningDate
            trainingScope = true
            mealsScope = true
            resumeToday = false
        case .edit(let window, _):
            startDate = window.startDate
            lastAwayDate = window.lastAwayDate
            trainingScope = window.hasTrainingScope
            mealsScope = window.hasMealsScope
            resumeToday = false
        case .endEarly(let window):
            startDate = window.startDate
            lastAwayDate = window.lastAwayDate
            trainingScope = window.hasTrainingScope
            mealsScope = window.hasMealsScope
            resumeToday = false
        }
    }

    init(
        startDate: String,
        lastAwayDate: String,
        trainingScope: Bool,
        mealsScope: Bool,
        resumeToday: Bool,
        locale: Locale = .current
    ) {
        self.startDate = startDate
        self.lastAwayDate = lastAwayDate
        self.trainingScope = trainingScope
        self.mealsScope = mealsScope
        self.resumeToday = resumeToday
        self.locale = locale
    }

    var selectedScopes: [VacationScope] {
        var scopes: [VacationScope] = []
        if trainingScope { scopes.append(.training) }
        if mealsScope { scopes.append(.meals) }
        return scopes
    }

    func validationMessage(mode: VacationEditorMode, planningDate: String) -> String? {
        guard VacationDates.isValid(startDate), VacationDates.isValid(lastAwayDate) else {
            return "Choose valid away dates."
        }
        if startDate > lastAwayDate {
            return "Last day away must be on or after the first day away."
        }
        if case .create = mode, startDate < planningDate {
            return "Vacation can’t start before \(formatted(planningDate))."
        }
        if case .edit(_, let isActive) = mode, !isActive, startDate < planningDate {
            return "Vacation can’t start before \(formatted(planningDate))."
        }
        if !isEndEarly(mode), selectedScopes.isEmpty {
            return "Choose at least one scope to pause."
        }
        if case .edit(_, let isActive) = mode, isActive, lastAwayDate < planningDate {
            return "Use End early to resume today or tomorrow."
        }
        if !hasChanges(mode: mode) {
            return "Change a date or scope before reviewing."
        }
        return nil
    }

    func hasChanges(mode: VacationEditorMode) -> Bool {
        switch mode {
        case .create, .endEarly:
            return true
        case .edit(let window, let isActive):
            let datesChanged = lastAwayDate != window.lastAwayDate
                || (!isActive && startDate != window.startDate)
            return datesChanged || Set(selectedScopes) != window.scopeSet
        }
    }

    func changeRequest(mode: VacationEditorMode, planningDate: String) -> VacationChangeRequest? {
        guard validationMessage(mode: mode, planningDate: planningDate) == nil else { return nil }
        switch mode {
        case .create:
            return VacationChangeRequest(
                action: .create,
                startDate: startDate,
                lastAwayDate: lastAwayDate,
                scopes: selectedScopes
            )
        case .edit(let window, let isActive):
            return VacationChangeRequest(
                action: .update,
                windowId: window.id,
                startDate: isActive ? nil : startDate,
                lastAwayDate: lastAwayDate,
                scopes: selectedScopes,
                effectiveDate: isActive ? tomorrow(after: planningDate) : nil
            )
        case .endEarly(let window):
            return VacationChangeRequest(
                action: .cancel,
                windowId: window.id,
                effectiveDate: resumeToday ? planningDate : tomorrow(after: planningDate)
            )
        }
    }

    func tomorrow(after planningDate: String) -> String {
        VacationDates.offset(planningDate, by: 1) ?? planningDate
    }

    private func isEndEarly(_ mode: VacationEditorMode) -> Bool {
        if case .endEarly = mode { return true }
        return false
    }

    private func formatted(_ date: String) -> String {
        VacationDateText.format(date, template: "EEE, MMM d", locale: locale) ?? date
    }
}
