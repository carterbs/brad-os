import Foundation

/// Independently selectable workflows paused by a vacation window.
public enum VacationScope: String, Codable, CaseIterable, Hashable, Sendable {
    case training
    case meals

    public var displayName: String {
        switch self {
        case .training: return "Pause scheduled training"
        case .meals: return "Pause meal planning"
        }
    }

    public var pausedDescription: String {
        switch self {
        case .training: return "Scheduled lifts and rides are paused."
        case .meals: return "Meal planning is paused for away dates."
        }
    }
}

/// Mutation actions accepted by POST /vacations.
public enum VacationAction: String, Codable, CaseIterable, Sendable {
    case create
    case update
    case cancel
}

/// Server-derived phase for one planning date.
public enum VacationPhase: String, Codable, Equatable, Sendable {
    case off
    case upcoming
    case active
    case returned
    case unknown
}

/// Inclusive civil-date interval with scoped pauses.
public struct VacationWindow: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let startDate: String
    public let lastAwayDate: String
    public let scopes: [VacationScope]

    public init(id: String, startDate: String, lastAwayDate: String, scopes: [VacationScope]) {
        self.id = id
        self.startDate = startDate
        self.lastAwayDate = lastAwayDate
        self.scopes = Self.normalize(scopes)
    }

    public init(id: String, startDate: String, lastAwayDate: String, scopes: Set<VacationScope>) {
        self.init(id: id, startDate: startDate, lastAwayDate: lastAwayDate, scopes: Array(scopes))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        startDate = try container.decode(String.self, forKey: .startDate)
        lastAwayDate = try container.decode(String.self, forKey: .lastAwayDate)
        scopes = Self.normalize(try container.decode([VacationScope].self, forKey: .scopes))
    }

    public enum CodingKeys: String, CodingKey {
        case id, startDate, lastAwayDate, scopes
    }

    public var scopeSet: Set<VacationScope> { Set(scopes) }

    public var isValid: Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && VacationDates.isValid(startDate)
            && VacationDates.isValid(lastAwayDate)
            && startDate <= lastAwayDate
            && !scopes.isEmpty
    }

    public func contains(_ date: String) -> Bool {
        isValid && date >= startDate && date <= lastAwayDate
    }

    public func isPaused(on date: String, scope: VacationScope) -> Bool {
        contains(date) && scopes.contains(scope)
    }

    public func returnDate(in timeZone: TimeZone) -> String? {
        guard isValid else { return nil }
        return VacationDates.offset(lastAwayDate, by: 1)
    }

    public func inclusiveDayCount(in timeZone: TimeZone) -> Int? {
        guard isValid else { return nil }
        return VacationDates.inclusiveDays(from: startDate, through: lastAwayDate)
    }

    public static func normalize(_ scopes: [VacationScope]) -> [VacationScope] {
        let unique = Set(scopes)
        return VacationScope.allCases.filter { unique.contains($0) }
    }
}

/// Metadata attached to a training obligation while it is paused.
public struct WorkoutVacationPause: Codable, Hashable, Sendable {
    public let windowId: String
    public let revision: Int
    public let scope: VacationScope
    public let startDate: String
    public let lastAwayDate: String
    public let activatedAt: Date

    public init(
        windowId: String,
        revision: Int,
        scope: VacationScope = .training,
        startDate: String,
        lastAwayDate: String,
        activatedAt: Date
    ) {
        self.windowId = windowId
        self.revision = revision
        self.scope = scope
        self.startDate = startDate
        self.lastAwayDate = lastAwayDate
        self.activatedAt = activatedAt
    }
}

public struct VacationPause: Codable, Equatable, Sendable {
    public let windowId: String
    public let revision: Int
    public let scope: VacationScope
    public let startDate: String
    public let lastAwayDate: String
    public let activatedAt: Date

    public init(
        windowId: String,
        revision: Int,
        scope: VacationScope,
        startDate: String,
        lastAwayDate: String,
        activatedAt: Date
    ) {
        self.windowId = windowId
        self.revision = revision
        self.scope = scope
        self.startDate = startDate
        self.lastAwayDate = lastAwayDate
        self.activatedAt = activatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        windowId = try container.decodeIfPresent(String.self, forKey: .windowId) ?? ""
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        scope = try container.decodeIfPresent(VacationScope.self, forKey: .scope) ?? .training
        startDate = try container.decodeIfPresent(String.self, forKey: .startDate) ?? ""
        lastAwayDate = try container.decodeIfPresent(String.self, forKey: .lastAwayDate) ?? ""
        activatedAt = try container.decodeIfPresent(Date.self, forKey: .activatedAt)
            ?? Date(timeIntervalSince1970: 0)
    }

    public enum CodingKeys: String, CodingKey {
        case windowId, revision, scope, startDate, lastAwayDate, activatedAt
    }
}

public struct VacationWeekMask: Codable, Equatable, Sendable {
    public let weekStart: String
    public let policyRevision: Int
    public let awayDayIndices: [Int]

    public init(weekStart: String, policyRevision: Int, awayDayIndices: [Int]) {
        self.weekStart = weekStart
        self.policyRevision = policyRevision
        self.awayDayIndices = awayDayIndices
    }
}

/// Verified policy snapshot returned by GET /vacations and POST /vacations.
public struct VacationSnapshot: Codable, Equatable, Sendable {
    public let revision: Int
    public let planningDate: String
    public let planningTimeZone: String
    public let verifiedAt: Date
    public let windows: [VacationWindow]

    public init(
        revision: Int,
        planningDate: String,
        planningTimeZone: String,
        verifiedAt: Date,
        windows: [VacationWindow]
    ) {
        self.revision = revision
        self.planningDate = planningDate
        self.planningTimeZone = planningTimeZone
        self.verifiedAt = verifiedAt
        self.windows = Self.sorted(windows)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decode(Int.self, forKey: .revision)
        planningDate = try container.decode(String.self, forKey: .planningDate)
        planningTimeZone = try container.decode(String.self, forKey: .planningTimeZone)
        verifiedAt = try container.decode(Date.self, forKey: .verifiedAt)
        windows = Self.sorted(try container.decode([VacationWindow].self, forKey: .windows))
    }

    public enum CodingKeys: String, CodingKey {
        case revision, planningDate, planningTimeZone, verifiedAt, windows
    }

    public var planningZone: TimeZone? {
        TimeZone(identifier: planningTimeZone)
    }

    public var isValid: Bool {
        revision >= 0 && VacationDates.isValid(planningDate) && planningZone != nil
            && windows.allSatisfy(\.isValid) && Self.hasNoOverlaps(windows)
    }

    public func window(withId id: String) -> VacationWindow? {
        windows.first { $0.id == id }
    }

    public func windows(on date: String) -> [VacationWindow] {
        windows.filter { $0.contains(date) }
    }

    public func pausedScopes(on date: String) -> Set<VacationScope> {
        windows(on: date).reduce(into: Set<VacationScope>()) { result, window in
            result.formUnion(window.scopes)
        }
    }

    public func isPaused(on date: String, scope: VacationScope) -> Bool {
        windows.contains { $0.isPaused(on: date, scope: scope) }
    }

    public func pause(on date: String, scope: VacationScope) -> VacationPause? {
        guard let window = windows.first(where: { $0.isPaused(on: date, scope: scope) }),
              let zone = planningZone,
              let activatedAt = VacationDates.startOfDay(for: window.startDate, in: zone) else {
            return nil
        }
        return VacationPause(
            windowId: window.id,
            revision: revision,
            scope: scope,
            startDate: window.startDate,
            lastAwayDate: window.lastAwayDate,
            activatedAt: activatedAt
        )
    }

    public func phase(on date: String) -> VacationPhase {
        guard isValid else { return .unknown }
        if windows.isEmpty { return .off }
        if windows.contains(where: { $0.contains(date) }) { return .active }
        if windows.contains(where: { $0.startDate > date }) { return .upcoming }
        if windows.contains(where: { $0.lastAwayDate < date }) { return .returned }
        return .off
    }

    public func state(on date: String) -> VacationState {
        let phase = phase(on: date)
        let active = windows.filter { $0.contains(date) }
        let upcoming = windows.filter { $0.startDate > date }.min(by: Self.windowOrder)
        let returned = windows.filter { $0.lastAwayDate < date }.max(by: Self.windowOrder)
        let focus = active.first ?? upcoming ?? returned
        return VacationState(
            phase: phase,
            planningDate: date,
            planningTimeZone: planningTimeZone,
            activeWindow: active.first,
            upcomingWindow: upcoming,
            returnedWindow: returned,
            pausedScopes: active.reduce(into: Set<VacationScope>()) { $0.formUnion($1.scopes) },
            returnDate: focus?.returnDate(in: planningZone ?? .gmt)
        )
    }

    public func state(at instant: Date) -> VacationState {
        guard let zone = planningZone else {
            return VacationState(
                phase: .unknown,
                planningDate: planningDate,
                planningTimeZone: planningTimeZone,
                activeWindow: nil,
                upcomingWindow: nil,
                returnedWindow: nil,
                pausedScopes: [],
                returnDate: nil
            )
        }
        return state(on: VacationDates.planningDate(for: instant, in: zone))
    }

    public func mealWeekMask(forWeekStarting weekStart: String) -> VacationWeekMask {
        guard VacationDates.isMonday(weekStart) else {
            return VacationWeekMask(weekStart: weekStart, policyRevision: revision, awayDayIndices: [])
        }
        var away: [Int] = []
        for dayOffset in 0..<7 {
            guard let date = VacationDates.offset(weekStart, by: dayOffset) else { continue }
            if isPaused(on: date, scope: .meals) { away.append(dayOffset) }
        }
        return VacationWeekMask(weekStart: weekStart, policyRevision: revision, awayDayIndices: away)
    }

    public func awayDayIndices(forWeekStarting weekStart: String, scope: VacationScope) -> [Int] {
        guard VacationDates.isMonday(weekStart) else { return [] }
        return (0..<7).compactMap { offset in
            guard let date = VacationDates.offset(weekStart, by: offset) else { return nil }
            return isPaused(on: date, scope: scope) ? offset : nil
        }
    }

    private static func sorted(_ windows: [VacationWindow]) -> [VacationWindow] {
        windows.sorted(by: windowOrder)
    }

    private static func windowOrder(_ lhs: VacationWindow, _ rhs: VacationWindow) -> Bool {
        if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
        return lhs.id < rhs.id
    }

    private static func hasNoOverlaps(_ windows: [VacationWindow]) -> Bool {
        let ordered = sorted(windows)
        guard ordered.count > 1 else {
            return Set(ordered.map(\.id)).count == ordered.count
        }
        for index in 1..<ordered.count {
            if ordered[index - 1].lastAwayDate >= ordered[index].startDate { return false }
        }
        return Set(ordered.map(\.id)).count == ordered.count
    }
}

/// UI-facing derived state for one planning date.
public struct VacationState: Equatable, Sendable {
    public let phase: VacationPhase
    public let planningDate: String
    public let planningTimeZone: String
    public let activeWindow: VacationWindow?
    public let upcomingWindow: VacationWindow?
    public let returnedWindow: VacationWindow?
    public let pausedScopes: Set<VacationScope>
    public let returnDate: String?

    public init(
        phase: VacationPhase,
        planningDate: String,
        planningTimeZone: String,
        activeWindow: VacationWindow?,
        upcomingWindow: VacationWindow?,
        returnedWindow: VacationWindow?,
        pausedScopes: Set<VacationScope>,
        returnDate: String?
    ) {
        self.phase = phase
        self.planningDate = planningDate
        self.planningTimeZone = planningTimeZone
        self.activeWindow = activeWindow
        self.upcomingWindow = upcomingWindow
        self.returnedWindow = returnedWindow
        self.pausedScopes = pausedScopes
        self.returnDate = returnDate
    }

    public var isActive: Bool { phase == .active }
    public var isUpcoming: Bool { phase == .upcoming }
    public var isOff: Bool { phase == .off }
    public var isUnknown: Bool { phase == .unknown }

    public static func unknown(planningDate: String = "", planningTimeZone: String = "") -> VacationState {
        VacationState(
            phase: .unknown,
            planningDate: planningDate,
            planningTimeZone: planningTimeZone,
            activeWindow: nil,
            upcomingWindow: nil,
            returnedWindow: nil,
            pausedScopes: [],
            returnDate: nil
        )
    }

    public static func off(planningDate: String = "", planningTimeZone: String = "") -> VacationState {
        VacationState(
            phase: .off,
            planningDate: planningDate,
            planningTimeZone: planningTimeZone,
            activeWindow: nil,
            upcomingWindow: nil,
            returnedWindow: nil,
            pausedScopes: [],
            returnDate: nil
        )
    }
}

/// Pure predicate mirroring the backend vacation service.
public func isPaused(_ snapshot: VacationSnapshot, date: String, scope: VacationScope) -> Bool {
    snapshot.isPaused(on: date, scope: scope)
}
