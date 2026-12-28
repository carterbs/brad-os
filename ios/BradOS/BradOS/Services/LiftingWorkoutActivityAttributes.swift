import ActivityKit
import Foundation
import BradOSCore

struct LiftingWorkoutActivityAttributes: ActivityAttributes {
    typealias ContentState = LiftingLiveActivityContent

    let workoutId: String
    let startedAt: Date
}
