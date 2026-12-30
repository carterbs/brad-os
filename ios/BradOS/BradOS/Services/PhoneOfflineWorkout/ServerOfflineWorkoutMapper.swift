import Foundation
import BradOSCore

enum ServerOfflineWorkoutMapper {
    static func prepare(
        _ response: ServerOfflineWorkoutPrepareResponse,
        scope: OfflineWorkoutScope
    ) throws -> PreparedOfflineWorkout {
        let sharedPackage = try sharedPackage(from: response.package, scope: scope)
        return PreparedOfflineWorkout(
            package: sharedPackage,
            serverPackage: response.package,
            serverScope: serverScope(from: scope)
        )
    }

    static func serverScope(from scope: OfflineWorkoutScope) -> ServerOfflineWorkoutScope {
        ServerOfflineWorkoutScope(
            installationId: scope.installationId,
            environment: serverEnvironment(for: scope.environment),
            pairingId: scope.pairingEpoch
        )
    }

    static func serverEnvironment(for environment: String) -> String {
        let lowercased = environment.lowercased()
        if let components = URLComponents(string: environment) {
            let host = components.host?.lowercased() ?? ""
            let path = components.path.lowercased()
            if host.contains("prod") || path.contains("prod") { return "prod" }
            if host.contains("dev") || path.contains("dev") { return "dev" }
        }
        if lowercased.contains("prod") { return "prod" }
        if lowercased.contains("dev") { return "dev" }
        return "dev"
    }

    static func sharedPackage(
        from serverPackage: ServerOfflineWorkoutPackage,
        scope: OfflineWorkoutScope
    ) throws -> OfflineWorkoutPackage {
        let timeZone = validTimeZone(serverPackage.timeZone) ?? TimeZone.current.identifier
        let exercises = serverPackage.exercises.map { exercise in
            OfflineWorkoutPackageExercise(
                exerciseId: exercise.exerciseId,
                name: exercise.exerciseName,
                order: exercise.order,
                restSeconds: exercise.restSeconds,
                warmupSets: exercise.warmupSets.map { warmup in
                    OfflineWorkoutWarmupSet(
                        warmupNumber: warmup.warmupNumber,
                        targetReps: warmup.targetReps,
                        targetWeight: warmup.targetWeight
                    )
                },
                sets: exercise.sets.map { set in
                    OfflineWorkoutPackageSet(
                        id: set.setId,
                        exerciseId: exercise.exerciseId,
                        setNumber: set.setNumber,
                        targetReps: set.targetReps,
                        targetWeight: set.targetWeight
                    )
                }
            )
        }
        let package = OfflineWorkoutPackage(
            schemaVersion: serverPackage.schemaVersion,
            packageId: serverPackage.packageId,
            workoutId: serverPackage.workoutId,
            mesocycleId: serverPackage.mesocycleId,
            planDayId: serverPackage.planDayId,
            planRevision: serverPackage.revision,
            weekNumber: serverPackage.weekNumber,
            scheduledLocalDate: serverPackage.scheduledDate,
            scheduledTimeZone: timeZone,
            generatedAt: serverPackage.generatedAt,
            expiresAt: serverPackage.expiresAt,
            sourceScope: scope,
            exercises: exercises
        )
        try package.validate()
        return package
    }

    /// Reattach missing server metadata only when the entire Watch projection matches.
    /// Preserve the original ID and instants for server validation and idempotent replay.
    static func restore(
        _ fresh: ServerOfflineWorkoutPackage,
        for original: OfflineWorkoutPackage
    ) throws -> ServerOfflineWorkoutPackage? {
        guard let expiresAt = original.expiresAt, fresh.status == "pending" else { return nil }
        let restored = ServerOfflineWorkoutPackage(
            protocolVersion: fresh.protocolVersion,
            schemaVersion: fresh.schemaVersion,
            packageId: original.packageId,
            sourceRevision: fresh.sourceRevision,
            generatedAt: original.generatedAt,
            expiresAt: expiresAt,
            revision: fresh.revision,
            workoutId: fresh.workoutId,
            status: fresh.status,
            mesocycleId: fresh.mesocycleId,
            planDayId: fresh.planDayId,
            weekNumber: fresh.weekNumber,
            durationWeeks: fresh.durationWeeks,
            scheduledDate: fresh.scheduledDate,
            timeZone: fresh.timeZone,
            planDayName: fresh.planDayName,
            exercises: fresh.exercises
        )
        let shared = try sharedPackage(from: restored, scope: original.sourceScope)
        return shared == original ? restored : nil
    }

    static func operation(
        _ operation: OfflineWorkoutOperation,
        scope: OfflineWorkoutScope,
        preparedPackage: ServerOfflineWorkoutPackage? = nil,
        expectedRevision: Int? = nil
    ) throws -> ServerOfflineWorkoutOperation {
        let kind = try serverKind(for: operation.kind)
        let payload = try serverPayload(
            for: operation,
            kind: operation.kind,
            preparedPackage: preparedPackage
        )
        let causalParents = causalParentIds(for: operation)
        guard causalParents.count <= 64 else {
            throw OfflineWorkoutAPIError.invalidOperationPayload("causalParentIds")
        }
        return ServerOfflineWorkoutOperation(
            protocolVersion: 1,
            operationId: operation.operationId,
            workoutId: operation.workoutId,
            attemptId: operation.attemptId,
            scope: serverScope(from: scope),
            writerId: operation.writerDeviceId,
            writerGeneration: operation.writerGeneration,
            localSequence: operation.localSequence,
            expectedRevision: expectedRevision ?? operation.expectedRevision ?? 0,
            causalParentIds: causalParents.isEmpty ? nil : causalParents,
            occurredAt: operation.clientTimestamp,
            kind: kind,
            payload: payload
        )
    }

    static func operationsResponse(
        _ response: ServerOfflineWorkoutOperationsResponse
    ) throws -> OfflineWorkoutOperationsResponse {
        let results = try response.results.map { result in
            try mapResult(
                result,
                workoutId: response.workoutId,
                attemptId: response.attemptId
            )
        }
        return OfflineWorkoutOperationsResponse(
            workoutId: response.workoutId,
            attemptId: response.attemptId,
            serverRevision: response.serverRevision,
            results: results
        )
    }

    static func receipt(from serverReceipt: ServerOfflineWorkoutReceipt) -> OfflineWorkoutReceipt {
        let mappings = serverReceipt.mapping.map { mapping in
            [OfflineWorkoutSetMapping(
                clientSetId: mapping.clientSetId,
                serverSetId: mapping.setId,
                exerciseId: mapping.exerciseId
            )]
        } ?? []
        let effects = (serverReceipt.effects ?? []).map { effect in
            OfflineWorkoutEffectReceipt(
                effectId: effect.effectId,
                kind: effectKind(effect.kind),
                status: effect.status == "applied" ? .completed : .failed,
                mandatory: true,
                completedAt: effect.status == "applied" ? serverReceipt.serverReceivedAt : nil,
                safeErrorCategory: nil
            )
        }
        return OfflineWorkoutReceipt(
            operationId: serverReceipt.operationId,
            workoutId: serverReceipt.workoutId,
            attemptId: serverReceipt.attemptId,
            status: receiptStatus(serverReceipt.status),
            serverRevision: serverReceipt.revision,
            acceptedAt: serverReceipt.serverReceivedAt,
            setMappings: mappings,
            effects: effects,
            isTerminal: serverReceipt.kind == "complete" || serverReceipt.workoutStatus == "completed",
            safeErrorCategory: nil
        )
    }

    private static func serverKind(for kind: OfflineWorkoutOperationKind) throws -> String {
        switch kind {
        case .start: return "start"
        case .logSet: return "logSet"
        case .skipSet: return "skipSet"
        case .correctSet: return "correctSet"
        case .unlogSet: return "unlogSet"
        case .addSet: return "addSet"
        case .removeSet: return "removeSet"
        case .reorderExercises: return "reorderExercises"
        case .complete: return "complete"
        case .undoSkipSet: throw OfflineWorkoutAPIError.unsupportedOperationKind("undoSkipSet")
        }
    }

    private static func serverPayload(
        for operation: OfflineWorkoutOperation,
        kind: OfflineWorkoutOperationKind,
        preparedPackage: ServerOfflineWorkoutPackage?
    ) throws -> ServerOfflineWorkoutOperationPayload {
        let payload = operation.payload
        switch kind {
        case .start:
            guard let preparedPackage else {
                throw OfflineWorkoutAPIError.missingPreparedPackageForStart
            }
            return .init(content: .start(
                package: preparedPackage,
                startedAt: payload.startedAt ?? operation.clientTimestamp,
                confirmedVacationRevision: payload.confirmedVacationRevision
            ))
        case .logSet:
            return .init(content: .logSet(
                setId: try requiredSetId(operation),
                actualReps: try requiredReps(operation),
                actualWeight: try requiredWeight(operation),
                recordedAt: operation.clientTimestamp
            ))
        case .skipSet:
            return .init(content: .skipSet(setId: try requiredSetId(operation)))
        case .correctSet:
            return .init(content: .correctSet(
                setId: try requiredSetId(operation),
                actualReps: try requiredReps(operation),
                actualWeight: try requiredWeight(operation),
                recordedAt: operation.clientTimestamp
            ))
        case .unlogSet:
            return .init(content: .unlogSet(setId: try requiredSetId(operation)))
        case .addSet:
            guard let clientSetId = payload.newSetId,
                  let exerciseId = payload.exerciseId,
                  let targetReps = payload.targetReps,
                  let targetWeight = payload.targetWeight else {
                throw OfflineWorkoutAPIError.missingOperationPayload(operation.operationId)
            }
            return .init(content: .addSet(
                clientSetId: clientSetId,
                exerciseId: exerciseId,
                setNumber: payload.newSetNumber,
                targetReps: targetReps,
                targetWeight: targetWeight
            ))
        case .removeSet:
            return .init(content: .removeSet(setId: try requiredSetId(operation)))
        case .reorderExercises:
            guard let order = payload.exerciseOrder, !order.isEmpty else {
                throw OfflineWorkoutAPIError.missingOperationPayload(operation.operationId)
            }
            return .init(content: .reorderExercises(exerciseOrder: order))
        case .complete:
            return .init(content: .complete(
                completedAt: payload.completedAt ?? operation.clientTimestamp,
                confirmedRemainingSets: payload.confirmedRemainingSets
            ))
        case .undoSkipSet:
            throw OfflineWorkoutAPIError.unsupportedOperationKind("undoSkipSet")
        }
    }

    private static func causalParentIds(for operation: OfflineWorkoutOperation) -> [String] {
        var ids: [String] = []
        if let causalParentId = operation.causalParentId {
            ids.append(causalParentId)
        }
        for prerequisite in operation.prerequisites where !ids.contains(prerequisite) {
            ids.append(prerequisite)
        }
        return ids
    }

    private static func requiredSetId(_ operation: OfflineWorkoutOperation) throws -> String {
        guard let setId = operation.payload.setId else {
            throw OfflineWorkoutAPIError.missingOperationPayload(operation.operationId)
        }
        return setId
    }

    private static func requiredReps(_ operation: OfflineWorkoutOperation) throws -> Int {
        guard let reps = operation.payload.actualReps else {
            throw OfflineWorkoutAPIError.missingOperationPayload(operation.operationId)
        }
        return reps
    }

    private static func requiredWeight(_ operation: OfflineWorkoutOperation) throws -> Double {
        guard let weight = operation.payload.actualWeight else {
            throw OfflineWorkoutAPIError.missingOperationPayload(operation.operationId)
        }
        return weight
    }

    private static func mapResult(
        _ result: ServerOfflineWorkoutOperationResult,
        workoutId: String,
        attemptId: String?
    ) throws -> OfflineWorkoutOperationResult {
        let status = try resultStatus(result.status)
        let receipt: OfflineWorkoutReceipt?
        switch status {
        case .accepted, .replayed:
            guard let serverReceipt = result.receipt else {
                throw OfflineWorkoutAPIError.missingReceipt(result.operationId)
            }
            receipt = ServerOfflineWorkoutMapper.receipt(from: serverReceipt)
        case .conflict, .rejected:
            receipt = result.receipt.map(ServerOfflineWorkoutMapper.receipt(from:))
                ?? failureReceipt(
                    result,
                    status: status,
                    workoutId: workoutId,
                    attemptId: attemptId
                )
        case .pendingDependency:
            receipt = result.receipt.map(ServerOfflineWorkoutMapper.receipt(from:))
        }
        return OfflineWorkoutOperationResult(
            operationId: result.operationId,
            status: status,
            receipt: receipt,
            errorCode: result.error?.code,
            errorMessage: result.error?.message
        )
    }

    private static func resultStatus(_ rawValue: String) throws -> OfflineWorkoutOperationResultStatus {
        switch rawValue {
        case "accepted": return .accepted
        case "replayed": return .replayed
        case "conflict": return .conflict
        case "rejected": return .rejected
        case "pending_dependency": return .pendingDependency
        default: throw OfflineWorkoutAPIError.unknownOperationResultStatus(rawValue)
        }
    }

    private static func failureReceipt(
        _ result: ServerOfflineWorkoutOperationResult,
        status: OfflineWorkoutOperationResultStatus,
        workoutId: String,
        attemptId: String?
    ) -> OfflineWorkoutReceipt {
        let code = result.error?.code ?? "other"
        let message = result.error?.message ?? code
        let conflict = status == .conflict
            ? OfflineWorkoutConflict(
                code: conflictCode(for: code),
                message: message,
                workoutId: workoutId,
                attemptId: attemptId,
                operationId: result.operationId,
                detectedAt: Date()
            )
            : nil
        return OfflineWorkoutReceipt(
            operationId: result.operationId,
            workoutId: workoutId,
            attemptId: attemptId,
            status: status == .conflict ? .conflict : .rejected,
            conflict: conflict,
            effects: [],
            isTerminal: false,
            safeErrorCategory: code
        )
    }

    private static func receiptStatus(_ rawValue: String) -> OfflineWorkoutReceiptStatus {
        switch rawValue {
        case "accepted": return .accepted
        case "conflict": return .conflict
        default: return .rejected
        }
    }

    private static func effectKind(_ rawValue: String) -> OfflineWorkoutEffectKind {
        switch rawValue {
        case "progression": return .progression
        case "history": return .history
        case "streak", "streaks": return .streaks
        case "notifications": return .notifications
        case "healthKit": return .healthKit
        default: return .other
        }
    }

    private static func conflictCode(for rawValue: String) -> OfflineWorkoutConflictCode {
        let normalized = rawValue.lowercased().filter { $0.isLetter || $0.isNumber }
        return conflictCodes[normalized] ?? .other
    }

    private static let conflictCodes: [String: OfflineWorkoutConflictCode] = [
        "stalerevision": .staleRevision,
        "duplicateoperationmismatch": .duplicateOperationMismatch,
        "invalidoperation": .invalidOperation,
        "unauthorizedscope": .unauthorizedScope,
        "notwriter": .notWriter,
        "missingprerequisite": .missingPrerequisite,
        "nonmonotonicsequence": .nonMonotonicSequence,
        "attemptcompleted": .attemptCompleted,
        "remainingsetsunconfirmed": .remainingSetsUnconfirmed,
        "cannotremoveperformedset": .cannotRemovePerformedSet,
        "unknownset": .unknownSet,
        "invalidsetstate": .invalidSetState,
        "duplicateset": .duplicateSet,
        "divergentattempts": .divergentAttempts,
        "competingsetvalues": .competingSetValues,
        "completionafterlog": .completionAfterLog,
        "custodyconflict": .custodyConflict,
        "unexpectedcustodytakeover": .unexpectedCustodyTakeover,
        "receiptmismatch": .receiptMismatch,
        "packageunavailable": .packageUnavailable,
        "stalepackage": .stalePackage,
        "invalidpackage": .invalidPackage,
        "schemaunsupported": .schemaUnsupported,
        "permanentvalidation": .permanentValidation
    ]

    private static func validTimeZone(_ identifier: String?) -> String? {
        guard let identifier, TimeZone(identifier: identifier) != nil else { return nil }
        return identifier
    }
}
