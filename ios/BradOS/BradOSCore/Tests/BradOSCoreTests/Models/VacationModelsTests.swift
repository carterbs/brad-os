import Foundation
import Testing
@testable import BradOSCore

@Suite("Vacation models and planning dates")
struct VacationModelsTests {
    private let newYork = TimeZone(identifier: "America/New_York") ?? .gmt

    @Test("snapshot decodes the shared camelCase contract")
    func snapshotDecodesCamelCaseContract() throws {
        let json = """
        {
          "revision": 3,
          "planningDate": "2027-01-15",
          "planningTimeZone": "America/New_York",
          "verifiedAt": "2027-01-15T15:00:00Z",
          "windows": [
            {
              "id": "window-1",
              "startDate": "2027-01-16",
              "lastAwayDate": "2027-01-24",
              "scopes": ["meals", "training"]
            }
          ]
        }
        """

        let snapshot = try makeDecoder().decode(VacationSnapshot.self, from: Data(json.utf8))

        #expect(snapshot.revision == 3)
        #expect(snapshot.planningDate == "2027-01-15")
        #expect(snapshot.planningTimeZone == "America/New_York")
        #expect(snapshot.windows.count == 1)
        #expect(snapshot.windows[0].scopes == [.training, .meals])
        #expect(snapshot.isValid)
    }

    @Test("civil dates preserve inclusive day counts, leap day, and DST boundaries")
    func civilDateArithmetic() {
        #expect(VacationDates.isValid("2027-01-16"))
        #expect(!VacationDates.isValid("2027-02-30"))
        #expect(!VacationDates.isValid("2027-1-6"))
        #expect(VacationDates.offset("2028-02-28", by: 1) == "2028-02-29")
        #expect(VacationDates.offset("2028-02-29", by: 1) == "2028-03-01")
        #expect(VacationDates.offset("2027-03-14", by: 1) == "2027-03-15")
        #expect(VacationDates.offset("2027-11-07", by: 1) == "2027-11-08")
        #expect(VacationDates.inclusiveDays(from: "2027-01-16", through: "2027-01-24") == 9)
        #expect(VacationDates.inclusiveDays(from: "2028-02-28", through: "2028-03-01") == 3)
        #expect(VacationDates.weekStart(for: "2027-01-16") == "2027-01-11")
        #expect(VacationDates.weekStart(for: "2027-01-18") == "2027-01-18")
        #expect(VacationDates.weekStart(for: "2027-01-25") == "2027-01-25")
        #expect(VacationDates.dayIndex(for: "2027-01-18") == 0)
        #expect(VacationDates.dayIndex(for: "2027-01-24") == 6)
    }

    @Test("planning date follows the server-owned zone across travel and midnight")
    func planningDateFollowsServerZone() throws {
        let snapshot = VacationSnapshot(
            revision: 3,
            planningDate: "2027-01-24",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: [VacationWindow(id: "window-1", startDate: "2027-01-16", lastAwayDate: "2027-01-24", scopes: [.training, .meals])]
        )
        let stillAway = try #require(ISO8601DateFormatter().date(from: "2027-01-25T00:30:00Z"))
        let resumed = try #require(ISO8601DateFormatter().date(from: "2027-01-25T05:00:00Z"))

        #expect(VacationDates.planningDate(for: stillAway, in: newYork) == "2027-01-24")
        #expect(snapshot.isPaused(on: "2027-01-24", scope: .training))
        #expect(VacationDates.planningDate(for: resumed, in: newYork) == "2027-01-25")
        #expect(!snapshot.isPaused(on: "2027-01-25", scope: .training))
        #expect(snapshot.state(at: stillAway).phase == .active)
        #expect(snapshot.state(at: resumed).phase == .returned)
    }

    @Test("paused eligibility matches inclusive windows and independent scopes")
    func pausedEligibilityAndPhases() {
        let snapshot = VacationSnapshot(
            revision: 4,
            planningDate: "2027-01-15",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: [
                VacationWindow(id: "both", startDate: "2027-01-16", lastAwayDate: "2027-01-20", scopes: [.training, .meals]),
                VacationWindow(id: "meals-only", startDate: "2027-01-21", lastAwayDate: "2027-01-24", scopes: [.meals])
            ]
        )

        #expect(!isPaused(snapshot, date: "2027-01-15", scope: .training))
        #expect(isPaused(snapshot, date: "2027-01-16", scope: .training))
        #expect(isPaused(snapshot, date: "2027-01-20", scope: .meals))
        #expect(!isPaused(snapshot, date: "2027-01-21", scope: .training))
        #expect(isPaused(snapshot, date: "2027-01-21", scope: .meals))
        #expect(!isPaused(snapshot, date: "2027-01-25", scope: .meals))
        #expect(snapshot.state(on: "2027-01-15").phase == .upcoming)
        #expect(snapshot.state(on: "2027-01-16").phase == .active)
        #expect(snapshot.state(on: "2027-01-24").phase == .active)
        #expect(snapshot.state(on: "2027-01-25").phase == .returned)
        #expect(snapshot.state(on: "2027-01-15").returnDate == "2027-01-21")
        #expect(snapshot.state(on: "2027-01-21").returnDate == "2027-01-25")
        #expect(snapshot.state(on: "2027-01-21").pausedScopes == [.meals])
        #expect(VacationSnapshot(
            revision: 1,
            planningDate: "2027-01-15",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(),
            windows: []
        ).state(on: "2027-01-15").phase == .off)
    }

    @Test("meal week mask uses Monday indices and the policy revision")
    func mealWeekMask() {
        let snapshot = VacationSnapshot(
            revision: 3,
            planningDate: "2027-01-15",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(),
            windows: [VacationWindow(id: "window-1", startDate: "2027-01-16", lastAwayDate: "2027-01-24", scopes: [.training, .meals])]
        )

        #expect(snapshot.mealWeekMask(forWeekStarting: "2027-01-11").awayDayIndices == [5, 6])
        #expect(snapshot.mealWeekMask(forWeekStarting: "2027-01-18").awayDayIndices == [0, 1, 2, 3, 4, 5, 6])
        #expect(snapshot.mealWeekMask(forWeekStarting: "2027-01-25").awayDayIndices.isEmpty)
        #expect(snapshot.mealWeekMask(forWeekStarting: "2027-01-18").policyRevision == 3)
    }

    @Test("invalid snapshots are rejected instead of becoming off")
    func invalidSnapshotsRejected() {
        let reversed = VacationSnapshot(
            revision: 1,
            planningDate: "2027-01-15",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(),
            windows: [VacationWindow(id: "bad", startDate: "2027-01-24", lastAwayDate: "2027-01-16", scopes: [.training])]
        )
        let overlap = VacationSnapshot(
            revision: 1,
            planningDate: "2027-01-15",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(),
            windows: [
                VacationWindow(id: "one", startDate: "2027-01-16", lastAwayDate: "2027-01-20", scopes: [.training]),
                VacationWindow(id: "two", startDate: "2027-01-20", lastAwayDate: "2027-01-24", scopes: [.meals])
            ]
        )
        let badZone = VacationSnapshot(
            revision: 1,
            planningDate: "2027-01-15",
            planningTimeZone: "Mars/Olympus",
            verifiedAt: Date(),
            windows: []
        )
        let emptyScopes = VacationWindow(id: "empty", startDate: "2027-01-16", lastAwayDate: "2027-01-16", scopes: [])

        #expect(!reversed.isValid)
        #expect(!overlap.isValid)
        #expect(!badZone.isValid)
        #expect(!emptyScopes.isValid)
    }

    @Test("preview and mutation commands decode and encode the wire contract")
    func previewAndMutationWireContract() throws {
        let previewJSON = """
        {
          "action": "create",
          "revision": 3,
          "planningDate": "2027-01-15",
          "planningTimeZone": "America/New_York",
          "verifiedAt": "2027-01-15T15:00:00Z",
          "effectiveDate": "2027-01-15",
          "days": 9,
          "returnDate": "2027-01-25",
          "phaseBefore": "off",
          "phaseAfter": "upcoming",
          "windowsBefore": [],
          "windowsAfter": [{"id":"window-1","startDate":"2027-01-16","lastAwayDate":"2027-01-24","scopes":["training","meals"]}],
          "targetWindow": {"id":"window-1","startDate":"2027-01-16","lastAwayDate":"2027-01-24","scopes":["training","meals"]},
          "training": {
            "changedDates": ["2027-01-16"],
            "pausedDatesBefore": [],
            "pausedDatesAfter": ["2027-01-16"],
            "liftCoverage": "complete",
            "liftIds": ["lift-1"],
            "rideIds": ["ride-1"],
            "inProgressWorkoutIds": ["active-1"],
            "rideCoverage": {
              "status": "partial",
              "coveredFrom": "2027-01-01",
              "coveredThrough": "2027-01-20",
              "unknownDates": ["2027-01-21"],
              "verifiedThrough": "2027-01-20",
              "cacheFetchedAt": "2027-01-15T14:00:00Z"
            }
          },
          "meals": {
            "changedDates": ["2027-01-16"],
            "pausedDatesBefore": [],
            "pausedDatesAfter": ["2027-01-16"],
            "weeks": [{"weekStart":"2027-01-11","awayDayIndices":[5,6]}]
          },
          "unchanged": ["Stored meal plans", "Intervals.icu calendar"]
        }
        """
        let preview = try makeDecoder().decode(VacationPreview.self, from: Data(previewJSON.utf8))
        #expect(preview.action == .create)
        #expect(preview.days == 9)
        #expect(preview.returnDate == "2027-01-25")
        #expect(preview.phaseBefore == .off)
        #expect(preview.phaseAfter == .upcoming)
        #expect(preview.training.liftIds == ["lift-1"])
        #expect(preview.training.rideCoverage.status == .partial)
        #expect(preview.training.rideCoverage.unknownDates == ["2027-01-21"])
        #expect(preview.meals.weeks[0].awayDayIndices == [5, 6])

        let change = VacationChangeRequest(
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.meals, .training]
        )
        let encodedChange = try JSONSerialization.jsonObject(with: makeEncoder().encode(change)) as? [String: Any]
        #expect(encodedChange?["action"] as? String == "create")
        #expect(encodedChange?["expectedRevision"] == nil)
        #expect(encodedChange?["mutationId"] == nil)
        #expect(encodedChange?["scopes"] as? [String] == ["training", "meals"])

        let mutation = VacationMutationRequest(
            expectedRevision: 3,
            mutationId: "mutation-1",
            action: .update,
            windowId: "window-1",
            scopes: [.training],
            effectiveDate: "2027-01-21"
        )
        let encodedMutation = try JSONSerialization.jsonObject(with: makeEncoder().encode(mutation)) as? [String: Any]
        #expect(encodedMutation?["expectedRevision"] as? Int == 3)
        #expect(encodedMutation?["mutationId"] as? String == "mutation-1")
        #expect(encodedMutation?["action"] as? String == "update")
        #expect(encodedMutation?["windowId"] as? String == "window-1")
        #expect(encodedMutation?["effectiveDate"] as? String == "2027-01-21")
    }

    @Test("workout vacation pause metadata decodes additively")
    func workoutVacationPauseDecodes() throws {
        let json = """
        {
          "id": "workout-1",
          "mesocycle_id": "meso-1",
          "plan_day_id": "day-1",
          "week_number": 2,
          "scheduled_date": "2027-01-18T05:00:00Z",
          "status": "pending",
          "vacation_pause": {
            "windowId": "window-1",
            "revision": 4,
            "scope": "training",
            "startDate": "2027-01-16",
            "lastAwayDate": "2027-01-24",
            "activatedAt": "2027-01-16T05:00:00Z"
          }
        }
        """

        let workout = try makeDecoder().decode(Workout.self, from: Data(json.utf8))

        #expect(workout.status == .pending)
        #expect(workout.vacationPause?.windowId == "window-1")
        #expect(workout.vacationPause?.revision == 4)
        #expect(workout.vacationPause?.scope == .training)
        #expect(workout.vacationPause?.startDate == "2027-01-16")
    }

    @Test("meal plan wire decodes dated identity and vacation mask while legacy stays readable")
    func mealPlanDatedWire() throws {
        let datedJSON = """
        {
          "id": "session-1",
          "week_start": "2027-01-18",
          "policy_revision": 5,
          "away_day_indices": [1, 2],
          "plan": [],
          "meals_snapshot": [],
          "history": [],
          "is_finalized": true,
          "created_at": "2027-01-15T15:00:00Z",
          "updated_at": "2027-01-15T15:00:00Z"
        }
        """
        let dated = try makeDecoder().decode(MealPlanSession.self, from: Data(datedJSON.utf8))
        #expect(dated.weekStart == "2027-01-18")
        #expect(dated.policyRevision == 5)
        #expect(dated.awayDayIndices == [1, 2])

        let legacyJSON = """
        {
          "id": "legacy-session",
          "plan": [],
          "meals_snapshot": [],
          "history": [],
          "is_finalized": true,
          "created_at": "2027-01-15T15:00:00Z",
          "updated_at": "2027-01-15T15:00:00Z"
        }
        """
        let legacy = try makeDecoder().decode(MealPlanSession.self, from: Data(legacyJSON.utf8))
        #expect(legacy.weekStart == nil)
        #expect(legacy.policyRevision == nil)
        #expect(legacy.awayDayIndices == nil)

        let generateJSON = """
        {
          "session_id": "session-2",
          "week_start": "2027-01-18",
          "policy_revision": 5,
          "away_day_indices": [1, 2],
          "plan": []
        }
        """
        let generated = try makeDecoder().decode(GenerateMealPlanResponse.self, from: Data(generateJSON.utf8))
        #expect(generated.weekStart == "2027-01-18")
        #expect(generated.policyRevision == 5)
        #expect(generated.awayDayIndices == [1, 2])
    }
}
