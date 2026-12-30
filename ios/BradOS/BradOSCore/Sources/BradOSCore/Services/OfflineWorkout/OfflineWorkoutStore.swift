import Foundation

/// Protected local journal, read model, custody, and replay engine for offline workouts.
public actor OfflineWorkoutStore {
    public static let currentSchemaVersion = OfflineWorkoutStoreDocument.currentSchemaVersion

    public let localDeviceId: String
    let storage: any OfflineWorkoutStorage
    let replayPolicy: OfflineWorkoutReplayPolicy
    let nowProvider: @Sendable () -> Date
    let jitterProvider: @Sendable (Int) -> Double
    var document: OfflineWorkoutStoreDocument
    var loadFailure: OfflineWorkoutStoreError?
    var corruptRawData: Data?
    var replayLeases: [String: OfflineWorkoutReplayLease] = [:]
    var replayLeaseByAttempt: [String: String] = [:]

    public init(
        scope: OfflineWorkoutScope? = nil,
        localDeviceId: String,
        storage: any OfflineWorkoutStorage,
        replayPolicy: OfflineWorkoutReplayPolicy = .standard,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        jitterProvider: @escaping @Sendable (Int) -> Double = { _ in Double.random(in: 0...1) }
    ) {
        self.localDeviceId = localDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.storage = storage
        self.replayPolicy = replayPolicy
        self.nowProvider = nowProvider
        self.jitterProvider = jitterProvider

        var loaded = OfflineWorkoutStoreDocument.empty
        var failure: OfflineWorkoutStoreError?
        var rawData: Data?
        do {
            if let data = try storage.load() {
                do {
                    loaded = try OfflineWorkoutWireCoding.decode(OfflineWorkoutStoreDocument.self, from: data)
                    try loaded.validateScopeKeys()
                } catch let error as OfflineWorkoutStoreError {
                    failure = error
                    rawData = data
                } catch {
                    failure = .corruptStorage
                    rawData = data
                }
            }
        } catch {
            failure = .storageFailure(.read)
        }

        if failure == nil, let scope {
            var changed = false
            _ = Self.activateScope(
                in: &loaded,
                scope: scope,
                now: nowProvider(),
                changed: &changed
            )
            if changed {
                do {
                    let data = try OfflineWorkoutWireCoding.encode(loaded)
                    try storage.save(data)
                } catch {
                    failure = .storageFailure(.write)
                }
            }
        }

        self.document = loaded
        self.loadFailure = failure
        self.corruptRawData = rawData
    }

    public static func makeFileBacked(
        scope: OfflineWorkoutScope? = nil,
        localDeviceId: String,
        directoryURL: URL? = nil,
        fileManager: FileManager = .default,
        replayPolicy: OfflineWorkoutReplayPolicy = .standard,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        jitterProvider: @escaping @Sendable (Int) -> Double = { _ in Double.random(in: 0...1) }
    ) throws -> OfflineWorkoutStore {
        let storage = try OfflineWorkoutFileStorage(
            directoryURL: directoryURL,
            fileManager: fileManager
        )
        return OfflineWorkoutStore(
            scope: scope,
            localDeviceId: localDeviceId,
            storage: storage,
            replayPolicy: replayPolicy,
            nowProvider: nowProvider,
            jitterProvider: jitterProvider
        )
    }

    // MARK: - Scope and document lifecycle

    public func currentScope() -> OfflineWorkoutScope? {
        guard loadFailure == nil else { return nil }
        return document.activeScope
    }

    public func storageSchemaVersion() -> Int? {
        guard loadFailure == nil else { return nil }
        return document.schemaVersion
    }

    public func recoveryData() -> Data? {
        if let corruptRawData {
            return corruptRawData
        }
        guard loadFailure != nil else { return nil }
        return try? storage.load()
    }

    public func quarantinedScopes() -> [OfflineWorkoutScope] {
        guard loadFailure == nil else { return [] }
        return document.scopes.values
            .filter(\.quarantined)
            .map(\.scope)
            .sorted { $0.identifier < $1.identifier }
    }

    @discardableResult
    public func activate(scope: OfflineWorkoutScope) async throws -> OfflineWorkoutScopeActivationResult {
        try requireLoaded()
        var next = document
        var changed = false
        let result = Self.activateScope(
            in: &next,
            scope: scope,
            now: nowProvider(),
            changed: &changed
        )
        if changed {
            try commit(next)
        }
        return result
    }

    @discardableResult
    public func clearDisposablePackages() async throws -> Int {
        let (scope, initial) = try activeState()
        var state = initial
        let removed = state.removeDisposablePackages()
        guard removed > 0 else { return 0 }
        try commitState(state, scope: scope)
        return removed
    }

    // MARK: - Prepared packages

    @discardableResult
    public func storePackage(
        _ package: OfflineWorkoutPackage,
        verifiedAt: Date? = nil
    ) async throws -> OfflineWorkoutCachedPackage {
        let (scope, initial) = try activeState()
        var state = initial
        try validate(package, for: scope)
        let now = nowProvider()
        let cached = try OfflineWorkoutCachedPackage(
            package: package,
            verifiedAt: verifiedAt ?? now,
            storedAt: now
        )
        if let existing = state.packages[package.packageId],
           existing.contentDigest != cached.contentDigest {
            throw OfflineWorkoutStoreError.invalidPackage("packageIdConflict")
        }
        state.packages[package.packageId] = cached
        try commitState(state, scope: scope)
        return cached
    }

    public func cachedPackage(forWorkoutId workoutId: String) async throws -> OfflineWorkoutCachedPackage? {
        let (_, state) = try activeState()
        return state.cachedPackage(forWorkoutId: workoutId)
    }

    public func cachedPackages() async throws -> [OfflineWorkoutCachedPackage] {
        let (_, state) = try activeState()
        return state.packages.values.sorted { lhs, rhs in
            if lhs.package.workoutId != rhs.package.workoutId {
                return lhs.package.workoutId < rhs.package.workoutId
            }
            return lhs.verifiedAt > rhs.verifiedAt
        }
    }

    public func evictPackage(packageId: String) async throws {
        let (scope, initial) = try activeState()
        var state = initial
        guard !state.unconfirmedPackageIds.contains(packageId) else {
            throw OfflineWorkoutStoreError.packageInUse
        }
        guard state.packages.removeValue(forKey: packageId) != nil else { return }
        try commitState(state, scope: scope)
    }

    // MARK: - Shared mutation helpers

    func requireLoaded() throws {
        if let loadFailure {
            throw loadFailure
        }
    }

    func requireActiveScope() throws -> OfflineWorkoutScope {
        try requireLoaded()
        guard let scope = document.activeScope else {
            throw OfflineWorkoutStoreError.scopeUnavailable
        }
        return scope
    }

    func activeState() throws -> (scope: OfflineWorkoutScope, state: OfflineWorkoutScopeState) {
        let scope = try requireActiveScope()
        return (scope, document.scopeState(for: scope))
    }

    func commitState(_ state: OfflineWorkoutScopeState, scope: OfflineWorkoutScope) throws {
        var next = document
        next.setScopeState(state)
        try commit(next)
    }

    func commit(_ nextDocument: OfflineWorkoutStoreDocument) throws {
        var updated = nextDocument
        updated.updatedAt = nowProvider()
        let data: Data
        do {
            data = try OfflineWorkoutWireCoding.encode(updated)
        } catch {
            throw OfflineWorkoutStoreError.invalidState("encoding")
        }
        do {
            try storage.save(data)
        } catch {
            throw OfflineWorkoutStoreError.storageFailure(.write)
        }
        document = updated
    }

    func validate(_ package: OfflineWorkoutPackage, for scope: OfflineWorkoutScope) throws {
        do {
            try package.validate()
        } catch let error as OfflineWorkoutPackageValidationError {
            throw OfflineWorkoutStoreError.invalidPackage(Self.detail(for: error))
        }
        guard package.sourceScope == scope else {
            throw OfflineWorkoutStoreError.scopeMismatch
        }
    }

    func requirePackage(packageId: String, in state: OfflineWorkoutScopeState) throws -> OfflineWorkoutPackage {
        guard let cached = state.packages[packageId] else {
            throw OfflineWorkoutStoreError.packageUnavailable
        }
        return cached.package
    }

    private static func activateScope(
        in document: inout OfflineWorkoutStoreDocument,
        scope: OfflineWorkoutScope,
        now: Date,
        changed: inout Bool
    ) -> OfflineWorkoutScopeActivationResult {
        if document.activeScope == scope {
            return activateExistingScope(scope, in: &document, changed: &changed)
        }
        let previous = document.activeScope
        let quarantine = quarantinePreviousScope(in: &document)
        activateNewScope(scope, in: &document, now: now)
        changed = true
        return OfflineWorkoutScopeActivationResult(
            activeScope: scope,
            previousScope: previous,
            quarantinedPreviousScope: quarantine.quarantined,
            clearedPackageCount: quarantine.cleared
        )
    }

    private static func activateExistingScope(
        _ scope: OfflineWorkoutScope,
        in document: inout OfflineWorkoutStoreDocument,
        changed: inout Bool
    ) -> OfflineWorkoutScopeActivationResult {
        if document.scopes[scope.identifier] == nil {
            document.setScopeState(.empty(scope: scope))
            changed = true
        }
        return OfflineWorkoutScopeActivationResult(
            activeScope: scope,
            previousScope: scope,
            quarantinedPreviousScope: false,
            clearedPackageCount: 0
        )
    }

    private static func quarantinePreviousScope(
        in document: inout OfflineWorkoutStoreDocument
    ) -> (quarantined: Bool, cleared: Int) {
        guard let previous = document.activeScope,
              var oldState = document.scopes[previous.identifier] else {
            return (false, 0)
        }
        let cleared = oldState.removeDisposablePackages()
        oldState.quarantined = oldState.hasUnconfirmedData
        document.setScopeState(oldState)
        return (oldState.quarantined, cleared)
    }

    private static func activateNewScope(
        _ scope: OfflineWorkoutScope,
        in document: inout OfflineWorkoutStoreDocument,
        now: Date
    ) {
        var newState = document.scopeState(for: scope)
        newState.quarantined = false
        document.setScopeState(newState)
        document.activeScope = scope
        document.updatedAt = now
    }

    private static func detail(for error: OfflineWorkoutPackageValidationError) -> String {
        if let detail = simpleDetail(for: error) {
            return detail
        }
        switch error {
        case .unsupportedSchemaVersion(let version): return "unsupportedSchemaVersion:\(version)"
        case .missingField(let field): return "missingField:\(field)"
        case .duplicateExerciseId(let id): return "duplicateExerciseId:\(id)"
        case .duplicateSetId(let id): return "duplicateSetId:\(id)"
        case .setExerciseMismatch(let id): return "setExerciseMismatch:\(id)"
        case .invalidSetNumber(let id): return "invalidSetNumber:\(id)"
        case .invalidTarget(let id): return "invalidTarget:\(id)"
        case .invalidRest(let id): return "invalidRest:\(id)"
        case .invalidWarmup(let id): return "invalidWarmup:\(id)"
        case .invalidLocalDate, .invalidTimeZone, .noExercises, .invalidExerciseName,
             .invalidExerciseOrder, .invalidExpiry, .invalidPackageHash:
            return "invalidPackage"
        }
    }

    private static func simpleDetail(for error: OfflineWorkoutPackageValidationError) -> String? {
        switch error {
        case .invalidLocalDate: return "invalidLocalDate"
        case .invalidTimeZone: return "invalidTimeZone"
        case .noExercises: return "noExercises"
        case .invalidExerciseName: return "invalidExerciseName"
        case .invalidExerciseOrder: return "invalidExerciseOrder"
        case .invalidExpiry: return "invalidExpiry"
        case .invalidPackageHash: return "invalidPackageHash"
        default: return nil
        }
    }
}

struct OfflineWorkoutReplayLease: Sendable {
    let leaseId: String
    let attemptId: String
    let expiresAt: Date
}
