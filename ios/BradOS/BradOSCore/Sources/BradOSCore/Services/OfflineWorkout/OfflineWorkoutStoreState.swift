import Foundation

struct OfflineWorkoutScopeState: Codable, Hashable, Sendable {
    let scope: OfflineWorkoutScope
    var quarantined: Bool
    var packages: [String: OfflineWorkoutCachedPackage]
    var attempts: [String: OfflineWorkoutAttemptSnapshot]
    var peerCustodies: [String: OfflineWorkoutCustody]
    var legacyDrafts: [String: OfflineWorkoutLegacyDraft]
    var lastSuccessfulSyncAt: Date?

    init(
        scope: OfflineWorkoutScope,
        quarantined: Bool = false,
        packages: [String: OfflineWorkoutCachedPackage] = [:],
        attempts: [String: OfflineWorkoutAttemptSnapshot] = [:],
        peerCustodies: [String: OfflineWorkoutCustody] = [:],
        legacyDrafts: [String: OfflineWorkoutLegacyDraft] = [:],
        lastSuccessfulSyncAt: Date? = nil
    ) {
        self.scope = scope
        self.quarantined = quarantined
        self.packages = packages
        self.attempts = attempts
        self.peerCustodies = peerCustodies
        self.legacyDrafts = legacyDrafts
        self.lastSuccessfulSyncAt = lastSuccessfulSyncAt
    }

    static func empty(scope: OfflineWorkoutScope) -> OfflineWorkoutScopeState {
        OfflineWorkoutScopeState(scope: scope)
    }

    var hasUnconfirmedData: Bool {
        let hasUnconfirmedAttempts = attempts.values.contains { !$0.isFullySynced }
        let hasUnresolvedLegacyDrafts = legacyDrafts.values.contains { $0.resolvedAt == nil }
        return hasUnconfirmedAttempts || hasUnresolvedLegacyDrafts || !peerCustodies.isEmpty
    }

    var unconfirmedPackageIds: Set<String> {
        var ids = Set<String>()
        for snapshot in attempts.values where !snapshot.isFullySynced {
            ids.insert(snapshot.attempt.packageId)
        }
        return ids
    }

    mutating func removeDisposablePackages() -> Int {
        let protectedIds = unconfirmedPackageIds
        let removableIds = packages.keys.filter { !protectedIds.contains($0) }
        for packageId in removableIds {
            packages.removeValue(forKey: packageId)
        }
        return removableIds.count
    }

    func cachedPackage(forWorkoutId workoutId: String) -> OfflineWorkoutCachedPackage? {
        packages.values
            .filter { $0.package.workoutId == workoutId }
            .sorted { lhs, rhs in
                if lhs.verifiedAt != rhs.verifiedAt {
                    return lhs.verifiedAt > rhs.verifiedAt
                }
                return lhs.storedAt > rhs.storedAt
            }
            .first
    }
}

struct OfflineWorkoutStoreDocument: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    var activeScope: OfflineWorkoutScope?
    var scopes: [String: OfflineWorkoutScopeState]
    var updatedAt: Date

    init(
        schemaVersion: Int = OfflineWorkoutStoreDocument.currentSchemaVersion,
        activeScope: OfflineWorkoutScope? = nil,
        scopes: [String: OfflineWorkoutScopeState] = [:],
        updatedAt: Date = Date(timeIntervalSince1970: 0)
    ) {
        self.schemaVersion = schemaVersion
        self.activeScope = activeScope
        self.scopes = scopes
        self.updatedAt = updatedAt
    }

    static let empty = OfflineWorkoutStoreDocument()

    mutating func scopeState(for scope: OfflineWorkoutScope) -> OfflineWorkoutScopeState {
        if let existing = scopes[scope.identifier] {
            return existing
        }
        return OfflineWorkoutScopeState.empty(scope: scope)
    }

    mutating func setScopeState(_ state: OfflineWorkoutScopeState) {
        scopes[state.scope.identifier] = state
    }

    func validateScopeKeys() throws {
        for (identifier, state) in scopes where identifier != state.scope.identifier {
            throw OfflineWorkoutStoreError.invalidState("scope key mismatch")
        }
        if let activeScope, scopes[activeScope.identifier]?.scope != activeScope {
            throw OfflineWorkoutStoreError.invalidState("active scope mismatch")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case activeScope
        case scopes
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard decodedVersion <= Self.currentSchemaVersion else {
            throw OfflineWorkoutStoreError.unsupportedSchemaVersion(decodedVersion)
        }
        schemaVersion = Self.currentSchemaVersion
        activeScope = try values.decodeIfPresent(OfflineWorkoutScope.self, forKey: .activeScope)
        scopes = try values.decodeIfPresent([String: OfflineWorkoutScopeState].self, forKey: .scopes) ?? [:]
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
    }
}

extension OfflineWorkoutScopeState {
    private enum CodingKeys: String, CodingKey {
        case scope
        case quarantined
        case packages
        case attempts
        case peerCustodies
        case legacyDrafts
        case lastSuccessfulSyncAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        scope = try values.decode(OfflineWorkoutScope.self, forKey: .scope)
        quarantined = try values.decodeIfPresent(Bool.self, forKey: .quarantined) ?? false
        packages = try values.decodeIfPresent([String: OfflineWorkoutCachedPackage].self, forKey: .packages) ?? [:]
        attempts = try values.decodeIfPresent([String: OfflineWorkoutAttemptSnapshot].self, forKey: .attempts) ?? [:]
        peerCustodies = try values.decodeIfPresent(
            [String: OfflineWorkoutCustody].self,
            forKey: .peerCustodies
        ) ?? [:]
        legacyDrafts = try values.decodeIfPresent(
            [String: OfflineWorkoutLegacyDraft].self,
            forKey: .legacyDrafts
        ) ?? [:]
        lastSuccessfulSyncAt = try values.decodeIfPresent(Date.self, forKey: .lastSuccessfulSyncAt)
    }
}
