import XCTest

@MainActor
final class TabUXTests: XCTestCase {
    private struct Sample: Decodable {
        let tab: String
        let milliseconds: Double
        let activationMilliseconds: Double
    }

    private struct RecoveryLayout: Decodable {
        let width: Double
        let height: Double
        let isLoaded: Bool
    }

    private struct Report: Decodable {
        let samples: [Sample]
        let didShowLoadingMeals: Bool
        let emptyMealsAppearances: Int
        let gaps: [String]
        let reads: [String: Int]

        var healthReads: Int {
            reads.filter { path, _ in
                path.hasPrefix("/health-sync/") || path.hasPrefix("/training/") || path.hasPrefix("/cycling/")
            }.values.reduce(0, +)
        }

        var mealReads: Int {
            reads.filter { path, _ in
                path.hasPrefix("/mealplans/") || path.hasPrefix("/vacations") || path == "/recipes" || path == "/ingredients"
            }.values.reduce(0, +)
        }

        let recoveryLayouts: [RecoveryLayout]
    }

    private func launch(on tab: String, arguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-skipSystemPrompts", "-reportTabUX"] + arguments
        app.launchEnvironment["BRAD_OS_INITIAL_TAB"] = tab
        app.launch()
        return app
    }

    // Starting on Today can warm the shared meal cache before the first tab switch.
    func testColdMealsShowsPlaceholderUntilPlanArrives() throws {
        let app = launch(on: "meals")
        defer { app.terminate() }
        let focusedDay = app.descendants(matching: .any)["meal-plan-focused-day"].firstMatch
        XCTAssertTrue(focusedDay.waitForExistence(timeout: 5))
        let report = try waitForReport(on: app.buttons["Meals"]) { $0.mealReads > 0 }
        XCTAssertTrue(report.didShowLoadingMeals)
        XCTAssertEqual(report.emptyMealsAppearances, 0, "The empty prompt appeared before a valid meal plan")
    }

    func testRefreshKeepsFinalizedMealPlanWhenNewerDraftExists() throws {
        let app = launch(on: "meals", arguments: ["-newerMealDraft"])
        defer { app.terminate() }
        let badge = app.staticTexts["Finalized"]
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        let refresh = app.buttons["Refresh meal plan"]
        refresh.tap()
        // Wait for the post-refresh read of the active session, so the test
        // cannot pass on the old badge while the latest lookup is in flight.
        _ = try waitForReport(on: app.buttons["Meals"]) {
            $0.reads["/mealplans/synthetic-meal-session", default: 0] > 0
        }
        XCTAssertTrue(refresh.isEnabled)
        XCTAssertTrue(badge.exists)
        XCTAssertTrue(app.descendants(matching: .any)["meal-plan-focused-day"].firstMatch.exists)
        attachScreen(app, name: "Finalized meal plan after refresh")
    }

    func testMissingRecipeShowsGroceryWarningAfterSuccessfulRefresh() throws {
        let app = launch(on: "meals", arguments: ["-newerMealDraft", "-missingMealRecipe"])
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["Finalized"].waitForExistence(timeout: 5))
        app.buttons["Refresh meal plan"].tap()
        _ = try waitForReport(on: app.buttons["Meals"]) {
            $0.reads["/mealplans/synthetic-meal-session", default: 0] > 0
        }
        let warning = app.descendants(matching: .any)["meal-plan-grocery-warning"].firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertTrue(warning.label.contains("Scrambled Eggs"))
        XCTAssertFalse(app.descendants(matching: .any)["meal-plan-cache-status"].firstMatch.exists)
        XCTAssertTrue(app.buttons["Save to Grocery List"].isEnabled)
        attachScreen(app, name: "Grocery list warning after successful refresh")
    }

    func testWorkoutShowsLastLoggedSetsAfterBatchLoad() {
        let app = launch(on: "today")
        defer { app.terminate() }
        let workout = app.buttons["today.nextWorkout.synthetic-workout-1"]
        XCTAssertTrue(workout.waitForExistence(timeout: 5))
        workout.tap()
        let bench = app.buttons["previous-session-disclosure-synthetic-bench"]
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS '132.5'"), object: bench
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        bench.tap()
        XCTAssertTrue(app.staticTexts["previous-session-date"].waitForExistence(timeout: 5))
        attachScreen(app, name: "Workout comparison loaded")
    }

    func testHealthAndMealsSwitches() throws {
        let app = launch(on: "today")
        defer { app.terminate() }

        let today = app.buttons["Today"]
        let start = try waitForReport(on: today) { $0.recoveryLayouts.last?.isLoaded == true }
        XCTAssertTrue(app.staticTexts["today.workoutsHeading"].exists)
        attachScreen(app, name: "Today")
        try checkRecovery(start.recoveryLayouts)

        let health = app.buttons["Health"]
        let meals = app.buttons["Meals"]
        let pinned = app.buttons["health.pins.edit"]
        let focusedDay = app.descendants(matching: .any)["meal-plan-focused-day"].firstMatch
        health.tap()
        XCTAssertTrue(pinned.waitForExistence(timeout: 5))
        XCTAssertFalse(focusedDay.exists)
        meals.tap()
        XCTAssertTrue(focusedDay.waitForExistence(timeout: 5))
        XCTAssertFalse(pinned.exists)
        let baseline = try waitForReport(on: meals) { $0.samples.count >= 2 }
        XCTAssertGreaterThan(baseline.healthReads, start.healthReads)
        XCTAssertGreaterThan(baseline.mealReads, 0)

        // Go straight back through the real tab buttons without waiting on network or chart work.
        for _ in 0..<3 {
            health.tap()
            meals.tap()
        }
        XCTAssertTrue(meals.isSelected)
        XCTAssertTrue(focusedDay.waitForExistence(timeout: 5))
        let result = try waitForReport(on: meals) { $0.samples.count >= 8 }
        attachScreen(app, name: "Meals")

        health.tap()
        XCTAssertTrue(pinned.waitForExistence(timeout: 5))
        attachScreen(app, name: "Health")
        check(result, after: baseline)

        // A tab rebuilt on each switch loses its selected category.
        let training = app.buttons["health.category.training"]
        training.tap()
        XCTAssertTrue(training.isSelected)
        meals.tap()
        XCTAssertFalse(training.exists)
        health.tap()
        XCTAssertTrue(training.isSelected)
    }

    private func checkRecovery(_ layouts: [RecoveryLayout]) throws {
        for layout in layouts {
            print("Recovery \(layout.isLoaded ? "loaded" : "placeholder"): \(layout.width) × \(layout.height) pt")
        }
        let loaded = try XCTUnwrap(layouts.last)
        // TabView can propose a narrow provisional width before mounting the page.
        // Check every sample at the final visible width, including intermediate sizes.
        let visible = layouts.filter { abs($0.width - loaded.width) <= 1 }
        XCTAssertTrue(visible.contains { !$0.isLoaded }, "Missing loading layout at \(loaded.width) pt")
        for layout in visible {
            XCTAssertEqual(layout.height, loaded.height, accuracy: 1, "Recovery moved the card below it")
        }
    }

    private func attachScreen(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func waitForReport(on button: XCUIElement, when ready: @escaping (Report) -> Bool) throws -> Report {
        let received = NSPredicate { _, _ in
            guard button.exists, let value = button.value as? String,
                  let report = try? JSONDecoder().decode(Report.self, from: Data(value.utf8)) else { return false }
            return ready(report)
        }
        let expectation = XCTNSPredicateExpectation(predicate: received, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed,
                       "Incomplete tab diagnostic: \(button.value ?? "missing")")
        let value = try XCTUnwrap(button.value as? String)
        return try JSONDecoder().decode(Report.self, from: Data(value.utf8))
    }

    private func check(_ result: Report, after baseline: Report) {
        let timings = result.samples.enumerated().map { index, sample in
            "\(sample.tab) \(index < 2 ? "first visit" : "return"): \(sample.milliseconds) ms (activated at \(sample.activationMilliseconds) ms)"
        }.joined(separator: "\n")
        let requests = result.reads.keys.sorted().map { path in
            "GET \(path): \(baseline.reads[path, default: 0]) → \(result.reads[path, default: 0])"
        }.joined(separator: "\n")
        let summary = """
        \(timings)
        \(requests)
        Display gaps over 250 ms: \(result.gaps)
        Health reads on return: \(result.healthReads - baseline.healthReads)
        Meal reads on return: \(result.mealReads - baseline.mealReads)
        Empty meal prompts: \(result.emptyMealsAppearances)
        """
        print(summary)
        let attachment = XCTAttachment(string: summary)
        attachment.name = "Health and Meals tab response"
        attachment.lifetime = .keepAlways
        add(attachment)

        // Report each regression even when an earlier budget fails.
        continueAfterFailure = true
        defer { continueAfterFailure = false }
        XCTAssertEqual(result.samples.map(\.tab), Array(repeating: ["Health", "Meals"], count: 4).flatMap { $0 })
        XCTAssertEqual(result.gaps.count, 0, "Display-link callback gap exceeded 250 ms while switching")
        XCTAssertEqual(result.emptyMealsAppearances, 0, "The empty meal prompt flashed over a valid plan")
        for path in ["/health-sync/history/v1/status", "/training/calendar", "/health-sync/baseline"] {
            XCTAssertGreaterThan(baseline.reads[path, default: 0], 0, "Missing Health fixture request for \(path)")
        }
        XCTAssertEqual(result.healthReads, baseline.healthReads, "Revisited Health issued more fixture requests")
        XCTAssertEqual(result.mealReads, baseline.mealReads, "Revisited Meals issued more fixture requests")
        for sample in result.samples {
            XCTAssertGreaterThan(sample.milliseconds, 0)
            XCTAssertLessThan(sample.milliseconds, 250, "Slow \(sample.tab) response")
        }
        for tab in ["Health", "Meals"] {
            let returns = result.samples.dropFirst(2).filter { $0.tab == tab }.map(\.milliseconds).sorted()
            guard returns.count == 3 else { return XCTFail("Missing return to \(tab)") }
            XCTAssertLessThan(returns[1], 100, "Median warm \(tab) response was \(returns[1]) ms")
        }
    }
}
