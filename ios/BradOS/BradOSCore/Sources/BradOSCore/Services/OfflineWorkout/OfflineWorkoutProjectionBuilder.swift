import Foundation

public enum OfflineWorkoutProjectionError: Error, Equatable, Sendable, LocalizedError {
    case duplicateOperation(String)
    case nonMonotonicSequence(Int)
    case invalidOperationSequence
    case duplicateStart
    case attemptAlreadyCompleted
    case unknownExercise(String)
    case unknownSet(String)
    case invalidSetState(String)
    case duplicateSet(String)
    case invalidExerciseOrder
    case remainingSetsUnconfirmed
    case invalidOperation(String)

    public var errorDescription: String? {
        switch self {
        case .duplicateOperation(let id): return "Duplicate operation: \(id)"
        case .nonMonotonicSequence(let sequence): return "Non-monotonic operation sequence: \(sequence)"
        case .invalidOperationSequence: return "Operation sequence must begin with Start"
        case .duplicateStart: return "Attempt already has a Start operation"
        case .attemptAlreadyCompleted: return "Attempt is already completed"
        case .unknownExercise(let id): return "Unknown exercise: \(id)"
        case .unknownSet(let id): return "Unknown set: \(id)"
        case .invalidSetState(let id): return "Invalid set state for set: \(id)"
        case .duplicateSet(let id): return "Duplicate set: \(id)"
        case .invalidExerciseOrder: return "Exercise order does not match the prepared package"
        case .remainingSetsUnconfirmed: return "Remaining sets require confirmation before completion"
        case .invalidOperation(let detail): return "Invalid operation: \(detail)"
        }
    }
}

public enum OfflineWorkoutProjectionBuilder {
    public static func build(
        package: OfflineWorkoutPackage,
        attempt: OfflineWorkoutAttempt,
        operations: [OfflineWorkoutOperation],
        receipts: [OfflineWorkoutReceipt]
    ) throws -> OfflineWorkoutAttemptProjection {
        var state = initialState(package: package, attempt: attempt)
        for operation in operations {
            try validateSequence(operation, state: &state, attempt: attempt)
            try apply(operation, to: &state, attempt: attempt)
            state.operationCount += 1
        }
        applyMappings(receipts, to: &state)
        if state.restState?.sourceOperationId == attempt.restDismissedOperationId {
            state.restState = nil
        }
        return try makeProjection(package: package, attempt: attempt, state: state, operations: operations)
    }

    public static func makeLocalSummary(
        projection: OfflineWorkoutAttemptProjection,
        confirmedRemainingSets: Bool
    ) -> OfflineWorkoutLocalSummary {
        OfflineWorkoutLocalSummary(
            attemptId: projection.attemptId,
            workoutId: projection.workoutId,
            startedAt: projection.startedAt,
            endedAt: projection.endedAt ?? projection.updatedAt,
            durationSeconds: projection.localDurationSeconds ?? 0,
            exerciseOrder: projection.exerciseOrder,
            exercises: projection.exercises,
            completedSetCount: projection.completedSetCount,
            skippedSetCount: projection.skippedSetCount,
            remainingSetCount: projection.pendingSetCount,
            confirmedRemainingSets: confirmedRemainingSets
        )
    }

    private static func initialState(
        package: OfflineWorkoutPackage,
        attempt: OfflineWorkoutAttempt
    ) -> OfflineWorkoutProjectionState {
        let exercises = package.exercises
            .sorted { $0.order < $1.order }
            .map { exercise in
                OfflineWorkoutProjectedExercise(
                    exerciseId: exercise.exerciseId,
                    name: exercise.name,
                    order: exercise.order,
                    restSeconds: exercise.restSeconds,
                    weightIncrement: exercise.weightIncrement,
                    weightUnit: exercise.weightUnit,
                    warmupSets: exercise.warmupSets,
                    sets: exercise.sets
                        .sorted { $0.setNumber < $1.setNumber }
                        .map { set in
                            OfflineWorkoutProjectedSet(
                                id: set.id,
                                exerciseId: set.exerciseId,
                                setNumber: set.setNumber,
                                targetReps: set.targetReps,
                                targetWeight: set.targetWeight,
                                weightUnit: set.weightUnit ?? exercise.weightUnit,
                                serverSetId: set.id
                            )
                        }
                )
            }
        return OfflineWorkoutProjectionState(
            exercises: exercises,
            exerciseOrder: exercises.map(\.exerciseId),
            status: attempt.status,
            startedAt: attempt.startedAt,
            lastSequence: 0
        )
    }

    private static func validateSequence(
        _ operation: OfflineWorkoutOperation,
        state: inout OfflineWorkoutProjectionState,
        attempt: OfflineWorkoutAttempt
    ) throws {
        try operation.validate()
        guard operation.workoutId == attempt.workoutId, operation.attemptId == attempt.attemptId else {
            throw OfflineWorkoutProjectionError.invalidOperation("identity")
        }
        guard state.seenOperationIds.insert(operation.operationId).inserted else {
            throw OfflineWorkoutProjectionError.duplicateOperation(operation.operationId)
        }
        guard operation.localSequence > state.lastSequence else {
            throw OfflineWorkoutProjectionError.nonMonotonicSequence(operation.localSequence)
        }
        if state.completedSeen {
            throw OfflineWorkoutProjectionError.attemptAlreadyCompleted
        }
        if operation.kind == .start {
            guard state.operationCount == 0, !state.startSeen else {
                throw OfflineWorkoutProjectionError.duplicateStart
            }
            state.startSeen = true
        } else if !state.startSeen {
            throw OfflineWorkoutProjectionError.invalidOperationSequence
        }
        state.lastSequence = operation.localSequence
    }

    private static func apply(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState,
        attempt: OfflineWorkoutAttempt
    ) throws {
        switch operation.kind {
        case .start:
            return
        case .logSet:
            try applyLogSet(operation, to: &state)
        case .skipSet:
            try applySkipSet(operation, to: &state)
        case .correctSet:
            try applyCorrectSet(operation, to: &state)
        case .unlogSet:
            try applyUnlogSet(operation, to: &state)
        case .undoSkipSet:
            try applyUndoSkipSet(operation, to: &state)
        case .reorderExercises:
            try applyReorder(operation, to: &state)
        case .addSet:
            try applyAddSet(operation, to: &state)
        case .removeSet:
            try applyRemoveSet(operation, to: &state)
        case .complete:
            try applyComplete(operation, to: &state, attempt: attempt)
        }
    }

    private static func applyLogSet(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        let location = try requireSet(operation.payload.setId, in: state.exercises)
        var set = state.exercises[location.exerciseIndex].sets[location.setIndex]
        guard !set.isRemoved, set.status == .pending else {
            throw OfflineWorkoutProjectionError.invalidSetState(set.id)
        }
        guard
            let reps = operation.payload.actualReps,
            reps >= 0,
            let weight = operation.payload.actualWeight,
            weight.isFinite,
            weight >= 0
        else {
            throw OfflineWorkoutProjectionError.invalidOperation("actuals")
        }
        set.status = .completed
        set.actualReps = reps
        set.actualWeight = weight
        set.completedAt = operation.clientTimestamp
        set.lastOperationId = operation.operationId
        state.exercises[location.exerciseIndex].sets[location.setIndex] = set
        state.currentExerciseId = set.exerciseId
        updateRestState(for: set, exerciseIndex: location.exerciseIndex, operation: operation, state: &state)
    }

    private static func updateRestState(
        for set: OfflineWorkoutProjectedSet,
        exerciseIndex: Int,
        operation: OfflineWorkoutOperation,
        state: inout OfflineWorkoutProjectionState
    ) {
        let exercise = state.exercises[exerciseIndex]
        guard exercise.restSeconds > 0 else {
            state.restState = nil
            return
        }
        state.restState = OfflineWorkoutRestState(
            startedAt: operation.clientTimestamp,
            deadline: operation.clientTimestamp.addingTimeInterval(TimeInterval(exercise.restSeconds)),
            targetSeconds: exercise.restSeconds,
            exerciseId: exercise.exerciseId,
            exerciseName: exercise.name,
            setNumber: set.setNumber,
            sourceOperationId: operation.operationId
        )
    }

    private static func applySkipSet(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        let location = try requireSet(operation.payload.setId, in: state.exercises)
        var set = state.exercises[location.exerciseIndex].sets[location.setIndex]
        guard !set.isRemoved, set.status == .pending else {
            throw OfflineWorkoutProjectionError.invalidSetState(set.id)
        }
        set.status = .skipped
        set.actualReps = nil
        set.actualWeight = nil
        set.completedAt = operation.clientTimestamp
        set.lastOperationId = operation.operationId
        state.exercises[location.exerciseIndex].sets[location.setIndex] = set
        state.currentExerciseId = set.exerciseId
    }

    private static func applyCorrectSet(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        let location = try requireSet(operation.payload.setId, in: state.exercises)
        var set = state.exercises[location.exerciseIndex].sets[location.setIndex]
        guard !set.isRemoved, set.status == .completed else {
            throw OfflineWorkoutProjectionError.invalidSetState(set.id)
        }
        guard
            let reps = operation.payload.actualReps,
            reps >= 0,
            let weight = operation.payload.actualWeight,
            weight.isFinite,
            weight >= 0
        else {
            throw OfflineWorkoutProjectionError.invalidOperation("actuals")
        }
        set.actualReps = reps
        set.actualWeight = weight
        set.lastOperationId = operation.operationId
        state.exercises[location.exerciseIndex].sets[location.setIndex] = set
    }

    private static func applyUnlogSet(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        let location = try requireSet(operation.payload.setId, in: state.exercises)
        var set = state.exercises[location.exerciseIndex].sets[location.setIndex]
        guard !set.isRemoved, set.status == .completed else {
            throw OfflineWorkoutProjectionError.invalidSetState(set.id)
        }
        if state.restState?.exerciseId == set.exerciseId, state.restState?.setNumber == set.setNumber {
            state.restState = nil
        }
        set.status = .pending
        set.actualReps = nil
        set.actualWeight = nil
        set.completedAt = nil
        set.lastOperationId = operation.operationId
        state.exercises[location.exerciseIndex].sets[location.setIndex] = set
    }

    private static func applyUndoSkipSet(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        let location = try requireSet(operation.payload.setId, in: state.exercises)
        var set = state.exercises[location.exerciseIndex].sets[location.setIndex]
        guard !set.isRemoved, set.status == .skipped else {
            throw OfflineWorkoutProjectionError.invalidSetState(set.id)
        }
        set.status = .pending
        set.actualReps = nil
        set.actualWeight = nil
        set.completedAt = nil
        set.lastOperationId = operation.operationId
        state.exercises[location.exerciseIndex].sets[location.setIndex] = set
    }

    private static func applyReorder(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        guard let order = operation.payload.exerciseOrder else {
            throw OfflineWorkoutProjectionError.invalidExerciseOrder
        }
        let currentIds = state.exercises.map(\.exerciseId)
        guard order.count == currentIds.count, Set(order) == Set(currentIds) else {
            throw OfflineWorkoutProjectionError.invalidExerciseOrder
        }
        let byId = Dictionary(uniqueKeysWithValues: state.exercises.map { ($0.exerciseId, $0) })
        var reordered: [OfflineWorkoutProjectedExercise] = []
        for (index, exerciseId) in order.enumerated() {
            guard var exercise = byId[exerciseId] else {
                throw OfflineWorkoutProjectionError.invalidExerciseOrder
            }
            exercise.order = index
            reordered.append(exercise)
        }
        state.exercises = reordered
        state.exerciseOrder = order
    }

    private static func applyAddSet(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        guard let exerciseId = operation.payload.exerciseId else {
            throw OfflineWorkoutProjectionError.invalidOperation("exerciseId")
        }
        guard let exerciseIndex = state.exercises.firstIndex(where: { $0.exerciseId == exerciseId }) else {
            throw OfflineWorkoutProjectionError.unknownExercise(exerciseId)
        }
        guard
            let newSetId = operation.payload.newSetId,
            let setNumber = operation.payload.newSetNumber,
            let targetReps = operation.payload.targetReps,
            let targetWeight = operation.payload.targetWeight,
            targetReps >= 0,
            targetWeight.isFinite,
            targetWeight >= 0,
            setNumber >= 1
        else {
            throw OfflineWorkoutProjectionError.invalidOperation("addSet")
        }
        let allSetIds = state.exercises.flatMap(\.sets).map(\.id)
        guard !allSetIds.contains(newSetId) else {
            throw OfflineWorkoutProjectionError.duplicateSet(newSetId)
        }
        let exercise = state.exercises[exerciseIndex]
        guard !exercise.sets.contains(where: { !$0.isRemoved && $0.setNumber == setNumber }) else {
            throw OfflineWorkoutProjectionError.duplicateSet(newSetId)
        }
        let newSet = OfflineWorkoutProjectedSet(
            id: newSetId,
            exerciseId: exerciseId,
            setNumber: setNumber,
            targetReps: targetReps,
            targetWeight: targetWeight,
            weightUnit: operation.payload.weightUnit ?? exercise.weightUnit,
            isSessionOnly: true,
            lastOperationId: operation.operationId
        )
        state.exercises[exerciseIndex].sets.append(newSet)
        state.exercises[exerciseIndex].sets.sort { $0.setNumber < $1.setNumber }
        state.currentExerciseId = exerciseId
    }

    private static func applyRemoveSet(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState
    ) throws {
        let location = try requireSet(operation.payload.setId, in: state.exercises)
        var set = state.exercises[location.exerciseIndex].sets[location.setIndex]
        guard !set.isRemoved else {
            throw OfflineWorkoutProjectionError.invalidSetState(set.id)
        }
        guard set.status == .pending else {
            throw OfflineWorkoutProjectionError.invalidSetState(set.id)
        }
        set.isRemoved = true
        set.lastOperationId = operation.operationId
        state.exercises[location.exerciseIndex].sets[location.setIndex] = set
    }

    private static func applyComplete(
        _ operation: OfflineWorkoutOperation,
        to state: inout OfflineWorkoutProjectionState,
        attempt: OfflineWorkoutAttempt
    ) throws {
        guard !state.completedSeen else {
            throw OfflineWorkoutProjectionError.attemptAlreadyCompleted
        }
        let pendingCount = state.exercises.flatMap(\.sets).filter(\.isPending).count
        guard operation.payload.confirmedRemainingSets || pendingCount == 0 else {
            throw OfflineWorkoutProjectionError.remainingSetsUnconfirmed
        }
        state.completedSeen = true
        let endedAt = operation.payload.completedAt ?? operation.clientTimestamp
        state.endedAt = endedAt
        state.localDurationSeconds = max(0, endedAt.timeIntervalSince(attempt.startedAt))
        state.status = attempt.status == .completedSynced ? .completedSynced : .completedLocally
    }

    private static func requireSet(
        _ setId: String?,
        in exercises: [OfflineWorkoutProjectedExercise]
    ) throws -> OfflineWorkoutSetLocation {
        guard let setId else {
            throw OfflineWorkoutProjectionError.invalidOperation("setId")
        }
        for (exerciseIndex, exercise) in exercises.enumerated() {
            if let setIndex = exercise.sets.firstIndex(where: { $0.id == setId }) {
                return OfflineWorkoutSetLocation(exerciseIndex: exerciseIndex, setIndex: setIndex)
            }
        }
        throw OfflineWorkoutProjectionError.unknownSet(setId)
    }

    private static func applyMappings(
        _ receipts: [OfflineWorkoutReceipt],
        to state: inout OfflineWorkoutProjectionState
    ) {
        let mappings = receipts
            .filter { $0.status == .accepted }
            .flatMap(\.setMappings)
        guard !mappings.isEmpty else { return }
        let mappingByClientId = Dictionary(
            mappings.map { ($0.clientSetId, $0.serverSetId) },
            uniquingKeysWith: { _, latest in latest }
        )
        for exerciseIndex in state.exercises.indices {
            for setIndex in state.exercises[exerciseIndex].sets.indices {
                let setId = state.exercises[exerciseIndex].sets[setIndex].id
                if let serverSetId = mappingByClientId[setId] {
                    state.exercises[exerciseIndex].sets[setIndex].serverSetId = serverSetId
                }
            }
        }
    }

    private static func makeProjection(
        package: OfflineWorkoutPackage,
        attempt: OfflineWorkoutAttempt,
        state: OfflineWorkoutProjectionState,
        operations: [OfflineWorkoutOperation]
    ) throws -> OfflineWorkoutAttemptProjection {
        let allSets = state.exercises.flatMap(\.sets).filter { !$0.isRemoved }
        let completed = allSets.filter { $0.status == .completed }.count
        let skipped = allSets.filter { $0.status == .skipped }.count
        let pending = allSets.filter { $0.status == .pending }.count
        let status = resolvedStatus(attempt: attempt, state: state)
        let endedAt = attempt.endedAt ?? state.endedAt
        let duration = attempt.localDurationSeconds
            ?? state.localDurationSeconds
            ?? endedAt.map { max(0, $0.timeIntervalSince(attempt.startedAt)) }
        let validCurrent = resolvedCurrentExercise(attempt: attempt, state: state)
        let restState = state.restState?.sourceOperationId == attempt.restDismissedOperationId
            ? nil
            : state.restState
        return OfflineWorkoutAttemptProjection(
            attemptId: attempt.attemptId,
            workoutId: attempt.workoutId,
            status: status,
            exerciseOrder: state.exerciseOrder,
            exercises: state.exercises,
            currentExerciseId: validCurrent,
            restState: restState,
            startedAt: attempt.startedAt,
            endedAt: endedAt,
            localDurationSeconds: duration,
            completedSetCount: completed,
            skippedSetCount: skipped,
            pendingSetCount: pending,
            lastOperationSequence: operations.last?.localSequence ?? attempt.lastAcceptedSequence,
            updatedAt: operations.last?.clientTimestamp ?? attempt.updatedAt
        )
    }

    private static func resolvedStatus(
        attempt: OfflineWorkoutAttempt,
        state: OfflineWorkoutProjectionState
    ) -> OfflineWorkoutAttemptStatus {
        if attempt.status == .completedSynced || attempt.status == .needsReview || attempt.status == .superseded {
            return attempt.status
        }
        return state.completedSeen ? .completedLocally : attempt.status
    }

    private static func resolvedCurrentExercise(
        attempt: OfflineWorkoutAttempt,
        state: OfflineWorkoutProjectionState
    ) -> String? {
        let validIds = Set(state.exerciseOrder)
        if let current = attempt.currentExerciseId, validIds.contains(current) {
            return current
        }
        if let current = state.currentExerciseId, validIds.contains(current) {
            return current
        }
        return state.exerciseOrder.first
    }
}

private struct OfflineWorkoutSetLocation {
    let exerciseIndex: Int
    let setIndex: Int
}

private struct OfflineWorkoutProjectionState {
    var exercises: [OfflineWorkoutProjectedExercise]
    var exerciseOrder: [String]
    var restState: OfflineWorkoutRestState?
    var currentExerciseId: String?
    var status: OfflineWorkoutAttemptStatus
    var startedAt: Date
    var endedAt: Date?
    var localDurationSeconds: Double?
    var lastSequence: Int
    var operationCount = 0
    var completedSeen = false
    var startSeen = false
    var seenOperationIds = Set<String>()
}
