import XCTest

@MainActor
final class LaunchUXTests: XCTestCase {
    private struct Budget: Decodable {
        let medianMs: Double
        let maxMs: Double
    }

    private struct Sample: Decodable {
        let metric: String
        let milliseconds: Double
        let outcome: String
    }

    func testTodayLaunchBudgets() throws {
        continueAfterFailure = false
        let bundle = Bundle(for: Self.self)
        let path = try XCTUnwrap(bundle.url(forResource: "LaunchUXBudgets", withExtension: "json"))
        let budgets = try JSONDecoder().decode([String: Budget].self, from: Data(contentsOf: path))
        XCTAssertEqual(budgets.count, 4)
        XCTAssertTrue(budgets.values.allSatisfy { $0.medianMs > 0 && $0.medianMs <= $0.maxMs })
        let app = XCUIApplication()
        app.launchArguments = ["-skipSystemPrompts", "-reportLaunchUX"]
        app.launchEnvironment["BRAD_OS_INITIAL_TAB"] = "today"

        // Warm the simulator's file caches while starting a fresh app process for every sample.
        let warmup = try collectLaunch(app: app, metrics: Set(budgets.keys))
        verifyNavigation(in: app)
        attach(warmup, name: "Warmup")

        var launches: [[String: Double]] = []
        for iteration in 1...7 {
            let launch = try collectLaunch(app: app, metrics: Set(budgets.keys))
            launches.append(launch)
            attach(launch, name: "Launch \(iteration)")
        }
        app.terminate()
        // Evaluate every budget so one failure does not hide the other metrics.
        continueAfterFailure = true
        check(launches, against: budgets)
    }

    private func collectLaunch(app: XCUIApplication, metrics: Set<String>) throws -> [String: Double] {
        if app.state != .notRunning { app.terminate() }
        app.launch()
        let report = app.staticTexts["today.uxLaunchSamples"]
        let ready = NSPredicate { _, _ in
            guard let samples = try? self.samples(in: report) else { return false }
            return metrics.isSubset(of: Set(samples.map(\.metric)))
        }
        let expectation = XCTNSPredicateExpectation(predicate: ready, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed,
                       "Missing launch samples. Received \(report.value ?? "none").")
        let samples = try samples(in: report)
        var timings: [String: Double] = [:]
        for sample in samples {
            XCTAssertNil(timings.updateValue(sample.milliseconds, forKey: sample.metric), "Duplicate: \(sample.metric)")
            XCTAssertEqual(sample.outcome, "success", "\(sample.metric) ended \(sample.outcome)")
            XCTAssertGreaterThan(sample.milliseconds, 0, "Invalid duration: \(sample.metric)")
            XCTAssertTrue(sample.milliseconds.isFinite, "Invalid duration: \(sample.metric)")
        }
        XCTAssertEqual(Set(timings.keys), metrics)
        XCTAssertLessThanOrEqual(
            try XCTUnwrap(timings["brad.ios.ux.today.first_data"]),
            try XCTUnwrap(timings["brad.ios.ux.today.last_data"])
        )
        XCTAssertLessThanOrEqual(
            try XCTUnwrap(timings["brad.ios.ux.today.last_data"]),
            try XCTUnwrap(timings["brad.ios.ux.today.settled"])
        )
        XCTAssertTrue(app.buttons["today.nextWorkout.synthetic-workout-1"].exists)
        return timings
    }

    private func samples(in report: XCUIElement) throws -> [Sample] {
        guard report.exists, let value = report.value as? String else { return [] }
        return try JSONDecoder().decode([Sample].self, from: Data(value.utf8))
    }

    private func verifyNavigation(in app: XCUIApplication) {
        let meals = app.buttons["Meals"]
        XCTAssertTrue(meals.isHittable)
        meals.tap()
        XCTAssertTrue(meals.isSelected)
        XCTAssertTrue(app.buttons["Today"].isHittable)
        app.buttons["Today"].tap()
        XCTAssertTrue(app.staticTexts["today.uxLaunchSamples"].waitForExistence(timeout: 5))
    }

    private func attach(_ timings: [String: Double], name: String) {
        let report = timings.keys.sorted().compactMap { key in
            timings[key].map { "\(key) \($0) ms" }
        }.joined(separator: "\n")
        print("\(name)\n\(report)")
        let attachment = XCTAttachment(string: report)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func check(_ launches: [[String: Double]], against budgets: [String: Budget]) {
        for (metric, budget) in budgets.sorted(by: { $0.key < $1.key }) {
            let samples = launches.compactMap { $0[metric] }.sorted()
            guard samples.count == launches.count, let slowest = samples.last else {
                XCTFail("Missing measurements for \(metric)")
                continue
            }
            let median = samples[samples.count / 2]
            print("\(metric) median \(median) ms, slowest \(slowest) ms")
            XCTAssertLessThanOrEqual(median, budget.medianMs, "\(metric) median across \(samples)")
            XCTAssertLessThanOrEqual(slowest, budget.maxMs, "\(metric) slowest across \(samples)")
        }
    }
}
