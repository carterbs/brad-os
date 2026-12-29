import XCTest
@testable import Brad_OS_Watch

final class WatchPresentationSymbolsTests: XCTestCase {
    func testLiftAndRideStatesAreDistinguishableWithoutColor() {
        let lift = makeActivityPresentation(source: .lift, relativeText: "Today", compactText: "Today")
        let ride = makeActivityPresentation(source: .ride, relativeText: "Tomorrow", compactText: "Tomorrow")

        XCTAssertEqual(WatchPresentationSymbols.symbolName(for: .nextSingle(lift)), "dumbbell.fill")
        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .nextSingle(lift)), "Today")
        XCTAssertEqual(WatchPresentationSymbols.symbolName(for: .nextSingle(ride)), "bicycle")
        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .nextSingle(ride)), "Tomorrow")

        let farLift = makeActivityPresentation(
            source: .lift,
            relativeText: "Fri, Jan 15",
            compactText: "Fri, Jan 15"
        )
        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .nextSingle(farLift)), "Fri")
    }

    func testActiveRestAndUncertainStatesUseDistinctSymbols() {
        XCTAssertEqual(WatchPresentationSymbols.symbolName(for: .resting(makeActive())), "timer")
        XCTAssertEqual(WatchPresentationSymbols.symbolName(for: .active(makeActive())), "dumbbell.fill")
        XCTAssertEqual(
            WatchPresentationSymbols.symbolName(for: .uncertainActive(WatchUncertainActivePresentation(workoutId: "workout-1"))),
            "questionmark.circle.fill"
        )
        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .resting(makeActive())), "Rest")
        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .active(makeActive())), "Resume")
    }

    func testPartialAndEmptyLabelsDoNotClaimNext() {
        let firstSync = WatchSchedulePartial(
            isFirstSync: true,
            lastSuccessfulSyncAt: nil,
            assessments: [],
            knownActivities: [],
            knownDateLabel: nil,
            timeZoneChanged: false,
            snapshotRevision: nil,
            windowStartDate: nil,
            windowEndDate: nil
        )
        let stale = WatchSchedulePartial(
            isFirstSync: false,
            lastSuccessfulSyncAt: Date(timeIntervalSince1970: 1_000),
            assessments: [],
            knownActivities: [],
            knownDateLabel: nil,
            timeZoneChanged: false,
            snapshotRevision: 1,
            windowStartDate: "2027-01-11",
            windowEndDate: "2027-01-24"
        )

        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .partial(firstSync)), "Sync")
        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .partial(stale)), "Check")
        XCTAssertEqual(WatchPresentationSymbols.circularLabel(for: .empty(horizonDays: 14)), "Open")
    }

    private func makeActivityPresentation(
        source: WatchActivitySource,
        relativeText: String,
        compactText: String
    ) -> WatchScheduledActivityPresentation {
        let dateLabel = WatchDateLabel(
            localDate: "2027-01-11",
            relativeText: relativeText,
            compactText: compactText,
            fullText: relativeText,
            isToday: relativeText == "Today",
            isTomorrow: relativeText == "Tomorrow"
        )
        let item = WatchScheduleItem(
            source: source,
            activityID: "activity-1",
            localDate: "2027-01-11",
            title: source == .lift ? "Upper body" : "Endurance ride",
            status: source == .lift ? .pending : .planned
        )
        return WatchScheduledActivityPresentation(
            item: item,
            dateLabel: dateLabel,
            freshness: .verified,
            isDefinitiveNext: true
        )
    }

    private func makeActive() -> WatchActivePresentation {
        WatchActivePresentation(
            workoutId: "workout-1",
            workoutName: "Upper body",
            exerciseId: "bench",
            exerciseName: "Bench Press",
            nextSetId: "set-2",
            nextSetNumber: 2,
            totalSets: 3,
            elapsedMinutes: 18,
            startedAt: Date(timeIntervalSince1970: 1_000),
            activeRevision: 1,
            verifiedAt: Date(timeIntervalSince1970: 2_000),
            isResting: false,
            restDeadline: nil,
            restRemainingSeconds: nil,
            restRevision: nil,
            opensCompletion: false,
            isConfirmed: true,
            progress: .pendingSet
        )
    }
}
