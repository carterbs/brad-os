import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("Vacation editor draft")
struct VacationEditorDraftTests {
    @Test("new setup defaults both scopes and builds a create request")
    func newSetupDefaults() throws {
        let draft = VacationEditorDraft(mode: .create, planningDate: "2027-01-15")
        let change = try #require(draft.changeRequest(mode: .create, planningDate: "2027-01-15"))

        #expect(draft.trainingScope)
        #expect(draft.mealsScope)
        #expect(draft.selectedScopes == [.training, .meals])
        #expect(draft.validationMessage(mode: .create, planningDate: "2027-01-15") == nil)
        #expect(change == VacationChangeRequest(
            action: .create,
            startDate: "2027-01-15",
            lastAwayDate: "2027-01-15",
            scopes: [.training, .meals]
        ))
    }

    @Test("create validation rejects no scopes, reversed dates, and past starts")
    func createValidation() {
        var draft = VacationEditorDraft(
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            trainingScope: false,
            mealsScope: false,
            resumeToday: false,
            locale: Locale(identifier: "en_US_POSIX")
        )
        #expect(draft.validationMessage(mode: .create, planningDate: "2027-01-15") == "Choose at least one scope to pause.")

        draft.mealsScope = true
        draft.startDate = "2027-01-24"
        draft.lastAwayDate = "2027-01-16"
        #expect(draft.validationMessage(mode: .create, planningDate: "2027-01-15") == "Last day away must be on or after the first day away.")

        draft.startDate = "2027-01-14"
        draft.lastAwayDate = "2027-01-16"
        #expect(draft.validationMessage(mode: .create, planningDate: "2027-01-15") == "Vacation can’t start before Fri, Jan 15.")
    }

    @Test("active edit omits the start date and applies scope changes tomorrow")
    func activeEditUsesTomorrow() throws {
        let window = VacationWindow(
            id: "window-1",
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )
        let mode = VacationEditorMode.edit(window: window, isActive: true)
        var draft = VacationEditorDraft(mode: mode, planningDate: "2027-01-20")
        draft.mealsScope = false
        let change = try #require(draft.changeRequest(mode: mode, planningDate: "2027-01-20"))

        #expect(change.action == .update)
        #expect(change.windowId == "window-1")
        #expect(change.startDate == nil)
        #expect(change.lastAwayDate == "2027-01-24")
        #expect(change.scopes == [.training])
        #expect(change.effectiveDate == "2027-01-21")
    }

    @Test("end early resumes tomorrow by default and today only when selected")
    func endEarlyEffectiveDates() throws {
        let window = VacationWindow(
            id: "window-1",
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )
        let mode = VacationEditorMode.endEarly(window: window)
        var draft = VacationEditorDraft(mode: mode, planningDate: "2027-01-20")
        let tomorrow = try #require(draft.changeRequest(mode: mode, planningDate: "2027-01-20"))

        #expect(tomorrow.action == .cancel)
        #expect(tomorrow.windowId == "window-1")
        #expect(tomorrow.effectiveDate == "2027-01-21")
        #expect(tomorrow.startDate == nil)
        #expect(tomorrow.lastAwayDate == nil)
        #expect(tomorrow.scopes == nil)

        draft.resumeToday = true
        let today = try #require(draft.changeRequest(mode: mode, planningDate: "2027-01-20"))
        #expect(today.effectiveDate == "2027-01-20")
    }

    @Test("an unchanged active edit cannot be reviewed")
    func unchangedEditRejected() {
        let window = VacationWindow(
            id: "window-1",
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )
        let mode = VacationEditorMode.edit(window: window, isActive: true)
        let draft = VacationEditorDraft(mode: mode, planningDate: "2027-01-20")

        #expect(!draft.hasChanges(mode: mode))
        #expect(draft.validationMessage(mode: mode, planningDate: "2027-01-20") == "Change a date or scope before reviewing.")
        #expect(draft.changeRequest(mode: mode, planningDate: "2027-01-20") == nil)
    }
}
