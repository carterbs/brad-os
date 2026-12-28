import XCTest
@testable import Brad_OS

final class WatchWorkoutIdentityTests: XCTestCase {
    func testSetLogRequestMustMatchTheActiveWorkout() {
        let request = WatchSetLogRequest(
            workoutId: "workout-current",
            setId: "set-2",
            exerciseId: "bench"
        )
        let missingIdentity = WatchSetLogRequest(
            workoutId: nil,
            setId: "set-2",
            exerciseId: "bench"
        )

        XCTAssertTrue(request.matchesWorkout("workout-current"))
        XCTAssertFalse(request.matchesWorkout("workout-old"))
        XCTAssertFalse(missingIdentity.matchesWorkout("workout-current"))
    }
}
