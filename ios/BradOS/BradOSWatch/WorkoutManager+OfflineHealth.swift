import CryptoKit
import Foundation
import HealthKit

enum WatchHealthSessionOwner: Equatable {
    case none
    case legacy
    case offline(workoutId: String)
}

enum WatchHealthWorkoutIdentity {
    static func externalUUIDString(for workoutId: String) -> String {
        if let existing = UUID(uuidString: workoutId) {
            return existing.uuidString.lowercased()
        }
        let digest = Array(SHA256.hash(data: Data(workoutId.utf8)).prefix(16))
        let uuid = UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
        return uuid.uuidString.lowercased()
    }
}

extension WorkoutManager: WatchHealthEffectExecuting {
    func authorizationStatus() -> WatchHealthAuthorization {
        guard HKHealthStore.isHealthDataAvailable() else { return .unavailable }
        switch healthStore.authorizationStatus(for: .workoutType()) {
        case .sharingAuthorized:
            return .authorized
        case .sharingDenied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .denied
        }
    }

    func requestAuthorization() async -> WatchHealthAuthorization {
        guard HKHealthStore.isHealthDataAvailable() else { return .unavailable }
        do {
            try await healthStore.requestAuthorization(
                toShare: [HKObjectType.workoutType(), HKQuantityType(.activeEnergyBurned)],
                read: [HKQuantityType(.heartRate), HKQuantityType(.activeEnergyBurned), HKQuantityType(.stepCount)]
            )
        } catch {
            return authorizationStatus()
        }
        let status = authorizationStatus()
        return status == .notDetermined ? .denied : status
    }

    func isSessionActive(workoutId: String) -> Bool {
        healthSessionOwner == .offline(workoutId: workoutId) && isWorkoutActive
    }

    func hasRecordedWorkout(workoutId: String) async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        let externalUUID = WatchHealthWorkoutIdentity.externalUUIDString(for: workoutId)
        let predicate = HKQuery.predicateForObjects(
            withMetadataKey: HKMetadataKeyExternalUUID,
            allowedValues: [externalUUID]
        )
        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: .workoutType(),
                predicate: predicate,
                limit: 1,
                sortDescriptors: nil
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: samples?.isEmpty == false)
            }
            healthStore.execute(query)
        }
    }

    func startWorkout(workoutId: String, startedAt: Date) async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw WatchHealthEffectExecutionError.unavailable
        }
        var status = authorizationStatus()
        if status == .notDetermined {
            status = await requestAuthorization()
        }
        guard status == .authorized else {
            throw status == .unavailable ? WatchHealthEffectExecutionError.unavailable : .denied
        }
        if await hasRecordedWorkout(workoutId: workoutId) { return }
        try ensureNoConflictingHealthSession(for: workoutId)
        let startDateValue = min(startedAt, Date())
        let externalUUID = WatchHealthWorkoutIdentity.externalUUIDString(for: workoutId)
        resetHealthMetrics()
        #if !targetEnvironment(simulator)
        do {
            let configuration = HKWorkoutConfiguration()
            configuration.activityType = .traditionalStrengthTraining
            configuration.locationType = .indoor
            session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            builder = session?.associatedWorkoutBuilder()
            session?.delegate = self
            builder?.delegate = self
            builder?.dataSource = HKLiveWorkoutDataSource(
                healthStore: healthStore,
                workoutConfiguration: configuration
            )
            guard let activeBuilder = builder else {
                throw WatchHealthEffectExecutionError.failed(category: "healthkit")
            }
            try await activeBuilder.addMetadata([HKMetadataKeyExternalUUID: externalUUID])
            session?.startActivity(with: startDateValue)
            try await activeBuilder.beginCollection(at: startDateValue)
        } catch {
            session = nil
            builder = nil
            healthSessionOwner = .none
            throw WatchHealthEffectExecutionError.failed(category: "healthkit")
        }
        #endif
        startDate = startDateValue
        isWorkoutActive = true
        healthSessionOwner = .offline(workoutId: workoutId)
        startElapsedTimer()
    }

    func finishWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws {
        guard endedAt >= startedAt else {
            throw WatchHealthEffectExecutionError.failed(category: "invalid_interval")
        }
        guard HKHealthStore.isHealthDataAvailable() else {
            throw WatchHealthEffectExecutionError.unavailable
        }
        if await hasRecordedWorkout(workoutId: workoutId) {
            cleanupOfflineHealthSession(workoutId: workoutId)
            return
        }
        if healthSessionOwner == .legacy, isWorkoutActive {
            throw WatchHealthEffectExecutionError.failed(category: "session_busy")
        }
        #if !targetEnvironment(simulator)
        if healthSessionOwner == .offline(workoutId: workoutId),
           let activeSession = session,
           let activeBuilder = builder {
            do {
                activeSession.stopActivity(with: endedAt)
                try await activeBuilder.endCollection(at: endedAt)
                _ = try await activeBuilder.finishWorkout()
                cleanupOfflineHealthSession(workoutId: workoutId)
                return
            } catch {
                clearRuntimeHealthSession()
                throw WatchHealthEffectExecutionError.failed(category: "healthkit")
            }
        }
        #endif
        let externalUUID = WatchHealthWorkoutIdentity.externalUUIDString(for: workoutId)
        #if !targetEnvironment(simulator)
        try await saveFinishedWorkout(
            externalUUID: externalUUID,
            startedAt: startedAt,
            endedAt: endedAt
        )
        #endif
        cleanupOfflineHealthSession(workoutId: workoutId)
    }
}

private extension WorkoutManager {
    func ensureNoConflictingHealthSession(for workoutId: String) throws {
        if isWorkoutActive {
            if healthSessionOwner == .offline(workoutId: workoutId) {
                throw WatchHealthEffectExecutionError.failed(category: "session_already_active")
            }
            throw WatchHealthEffectExecutionError.failed(category: "session_busy")
        }
    }

    func resetHealthMetrics() {
        heartRate = 0
        maxHeartRate = 0
        activeCalories = 0
        elapsedTime = 0
    }

    func cleanupOfflineHealthSession(workoutId: String) {
        guard healthSessionOwner == .offline(workoutId: workoutId)
            || healthSessionOwner == .none else { return }
        clearRuntimeHealthSession()
    }

    func clearRuntimeHealthSession() {
        #if !targetEnvironment(simulator)
        session?.end()
        session = nil
        builder = nil
        #endif
        isWorkoutActive = false
        stopElapsedTimer()
        startDate = nil
        healthSessionOwner = .none
    }

    #if !targetEnvironment(simulator)
    func saveFinishedWorkout(
        externalUUID: String,
        startedAt: Date,
        endedAt: Date
    ) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor
        let workoutBuilder = HKWorkoutBuilder(
            healthStore: healthStore,
            configuration: configuration,
            device: nil
        )
        do {
            try await workoutBuilder.beginCollection(at: startedAt)
            try await workoutBuilder.addMetadata([HKMetadataKeyExternalUUID: externalUUID])
            try await workoutBuilder.endCollection(at: endedAt)
            _ = try await finish(workoutBuilder)
        } catch {
            throw WatchHealthEffectExecutionError.failed(category: "healthkit")
        }
    }

    func finish(_ workoutBuilder: HKWorkoutBuilder) async throws -> HKWorkout? {
        try await withCheckedThrowingContinuation { continuation in
            workoutBuilder.finishWorkout { workout, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: workout)
                }
            }
        }
    }
    #endif
}
