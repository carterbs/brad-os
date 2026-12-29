import Foundation

/// Read-only change command accepted by POST /vacations/preview.
public struct VacationChangeRequest: Codable, Equatable, Sendable {
    public let action: VacationAction
    public let windowId: String?
    public let startDate: String?
    public let lastAwayDate: String?
    public let scopes: [VacationScope]?
    public let effectiveDate: String?

    public init(
        action: VacationAction,
        windowId: String? = nil,
        startDate: String? = nil,
        lastAwayDate: String? = nil,
        scopes: [VacationScope]? = nil,
        effectiveDate: String? = nil
    ) {
        self.action = action
        self.windowId = windowId
        self.startDate = startDate
        self.lastAwayDate = lastAwayDate
        self.scopes = scopes.map(VacationWindow.normalize)
        self.effectiveDate = effectiveDate
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        action = try container.decode(VacationAction.self, forKey: .action)
        windowId = try container.decodeIfPresent(String.self, forKey: .windowId)
        startDate = try container.decodeIfPresent(String.self, forKey: .startDate)
        lastAwayDate = try container.decodeIfPresent(String.self, forKey: .lastAwayDate)
        scopes = try container.decodeIfPresent([VacationScope].self, forKey: .scopes).map(VacationWindow.normalize)
        effectiveDate = try container.decodeIfPresent(String.self, forKey: .effectiveDate)
    }

    public enum CodingKeys: String, CodingKey {
        case action, windowId, startDate, lastAwayDate, scopes, effectiveDate
    }
}

/// Idempotent mutation command accepted by POST /vacations.
public struct VacationMutationRequest: Codable, Equatable, Sendable {
    public let expectedRevision: Int
    public let mutationId: String
    public let action: VacationAction
    public let windowId: String?
    public let startDate: String?
    public let lastAwayDate: String?
    public let scopes: [VacationScope]?
    public let effectiveDate: String?

    public init(
        expectedRevision: Int,
        mutationId: String = UUID().uuidString,
        action: VacationAction,
        windowId: String? = nil,
        startDate: String? = nil,
        lastAwayDate: String? = nil,
        scopes: [VacationScope]? = nil,
        effectiveDate: String? = nil
    ) {
        self.expectedRevision = expectedRevision
        self.mutationId = mutationId
        self.action = action
        self.windowId = windowId
        self.startDate = startDate
        self.lastAwayDate = lastAwayDate
        self.scopes = scopes.map(VacationWindow.normalize)
        self.effectiveDate = effectiveDate
    }

    public init(
        expectedRevision: Int,
        mutationId: String = UUID().uuidString,
        change: VacationChangeRequest
    ) {
        self.init(
            expectedRevision: expectedRevision,
            mutationId: mutationId,
            action: change.action,
            windowId: change.windowId,
            startDate: change.startDate,
            lastAwayDate: change.lastAwayDate,
            scopes: change.scopes,
            effectiveDate: change.effectiveDate
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        expectedRevision = try container.decode(Int.self, forKey: .expectedRevision)
        mutationId = try container.decode(String.self, forKey: .mutationId)
        action = try container.decode(VacationAction.self, forKey: .action)
        windowId = try container.decodeIfPresent(String.self, forKey: .windowId)
        startDate = try container.decodeIfPresent(String.self, forKey: .startDate)
        lastAwayDate = try container.decodeIfPresent(String.self, forKey: .lastAwayDate)
        scopes = try container.decodeIfPresent([VacationScope].self, forKey: .scopes).map(VacationWindow.normalize)
        effectiveDate = try container.decodeIfPresent(String.self, forKey: .effectiveDate)
    }

    public enum CodingKeys: String, CodingKey {
        case expectedRevision, mutationId, action, windowId, startDate, lastAwayDate, scopes, effectiveDate
    }

    public var change: VacationChangeRequest {
        VacationChangeRequest(
            action: action,
            windowId: windowId,
            startDate: startDate,
            lastAwayDate: lastAwayDate,
            scopes: scopes,
            effectiveDate: effectiveDate
        )
    }

    /// Idempotent retries keep one payload even when callers generate a fresh mutation id.
    public func matchesRequestPayload(_ other: VacationMutationRequest) -> Bool {
        expectedRevision == other.expectedRevision && change == other.change
    }
}

/// Result of a save attempt. Only `.saved` represents verified persisted state.
public enum VacationSaveOutcome: Equatable, Sendable {
    case saved(VacationSnapshot)
    case conflict(VacationSnapshot?)
    case verificationPending(mutationId: String)
    case rejected(code: APIErrorCode, message: String)
}
