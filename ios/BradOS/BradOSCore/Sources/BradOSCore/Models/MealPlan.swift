import Foundation

/// Track within a meal plan slot
public enum MealTrack: String, Codable, Sendable, CaseIterable {
    case family
    case adult

    public var compactLabel: String {
        switch self {
        case .family: return "Family"
        case .adult: return "Adult"
        }
    }
}

/// A single entry in a meal plan (one meal slot for one day)
public struct MealPlanEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String { slotKey }
    public var slotKey: String { "\(dayIndex)-\(mealTrack.rawValue)-\(mealType.rawValue)" }
    public let dayIndex: Int
    public let mealTrack: MealTrack
    public let mealType: MealType
    public let mealId: String?
    public let mealName: String?

    public enum CodingKeys: String, CodingKey {
        case dayIndex = "day_index"
        case mealTrack = "meal_track"
        case mealType = "meal_type"
        case mealId = "meal_id"
        case mealName = "meal_name"
    }

    public init(
        dayIndex: Int,
        mealTrack: MealTrack = .family,
        mealType: MealType,
        mealId: String?,
        mealName: String?
    ) {
        self.dayIndex = dayIndex
        self.mealTrack = mealTrack
        self.mealType = mealType
        self.mealId = mealId
        self.mealName = mealName
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dayIndex = try container.decode(Int.self, forKey: .dayIndex)
        mealTrack = try container.decodeIfPresent(MealTrack.self, forKey: .mealTrack) ?? .family
        mealType = try container.decode(MealType.self, forKey: .mealType)
        mealId = try container.decodeIfPresent(String.self, forKey: .mealId)
        mealName = try container.decodeIfPresent(String.self, forKey: .mealName)
    }

    public var slotSortOrder: Int {
        switch (mealTrack, mealType) {
        case (.family, .breakfast): return 0
        case (.adult, .breakfast): return 1
        case (.family, .lunch): return 2
        case (.family, .dinner): return 3
        case (.adult, .lunch): return 4
        case (.adult, .dinner): return 5
        }
    }

    public var displayLabel: String {
        if mealTrack == .family && mealType == .breakfast {
            return "Kids Breakfast"
        }
        return "\(mealTrack.compactLabel) \(mealType.rawValue.capitalized)"
    }
}

/// An operation to swap a meal in the plan during critique
public struct CritiqueOperation: Codable, Hashable, Sendable {
    public let dayIndex: Int
    public let mealTrack: MealTrack
    public let mealType: MealType
    public let newMealId: String?

    public enum CodingKeys: String, CodingKey {
        case dayIndex = "day_index"
        case mealTrack = "meal_track"
        case mealType = "meal_type"
        case newMealId = "new_meal_id"
    }

    public init(
        dayIndex: Int,
        mealTrack: MealTrack = .family,
        mealType: MealType,
        newMealId: String?
    ) {
        self.dayIndex = dayIndex
        self.mealTrack = mealTrack
        self.mealType = mealType
        self.newMealId = newMealId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dayIndex = try container.decode(Int.self, forKey: .dayIndex)
        mealTrack = try container.decodeIfPresent(MealTrack.self, forKey: .mealTrack) ?? .family
        mealType = try container.decode(MealType.self, forKey: .mealType)
        newMealId = try container.decodeIfPresent(String.self, forKey: .newMealId)
    }
}

/// Role of a message in the conversation history
public enum MessageRole: String, Codable, Sendable {
    case user
    case assistant
}

/// A message in the critique conversation history
public struct ConversationMessage: Identifiable, Codable, Hashable, Sendable {
    public var id: String { "\(role.rawValue)-\(content.hashValue)" }
    public let role: MessageRole
    public let content: String
    public let operations: [CritiqueOperation]?

    public enum CodingKeys: String, CodingKey {
        case role, content, operations
    }

    public init(
        role: MessageRole,
        content: String,
        operations: [CritiqueOperation]? = nil
    ) {
        self.role = role
        self.content = content
        self.operations = operations
    }
}

/// A full meal plan session with plan, meals snapshot, and conversation history
public struct MealPlanSession: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let plan: [MealPlanEntry]
    public let mealsSnapshot: [Meal]
    public let history: [ConversationMessage]
    public let isFinalized: Bool
    public let createdAt: Date
    public let updatedAt: Date
    public let weekStart: String?
    public let policyRevision: Int?
    public let awayDayIndices: [Int]?

    public enum CodingKeys: String, CodingKey {
        case id, plan, history
        case mealsSnapshot = "meals_snapshot"
        case isFinalized = "is_finalized"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case weekStart = "week_start"
        case policyRevision = "policy_revision"
        case awayDayIndices = "away_day_indices"
    }

    public init(
        id: String,
        plan: [MealPlanEntry],
        mealsSnapshot: [Meal],
        history: [ConversationMessage],
        isFinalized: Bool,
        createdAt: Date,
        updatedAt: Date,
        weekStart: String? = nil,
        policyRevision: Int? = nil,
        awayDayIndices: [Int]? = nil
    ) {
        self.id = id
        self.plan = plan
        self.mealsSnapshot = mealsSnapshot
        self.history = history
        self.isFinalized = isFinalized
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.weekStart = weekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        self.policyRevision = policyRevision.flatMap { $0 >= 0 ? $0 : nil }
        self.awayDayIndices = awayDayIndices.map(Self.normalizedAwayDayIndices)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let decodedPlan = try container.decode([DecodedMealPlanEntry].self, forKey: .plan)
        mealsSnapshot = try container.decode([Meal].self, forKey: .mealsSnapshot)
        history = try container.decode([ConversationMessage].self, forKey: .history)
        isFinalized = try container.decode(Bool.self, forKey: .isFinalized)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let rawWeekStart = try container.decodeIfPresent(String.self, forKey: .weekStart)
        weekStart = rawWeekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        let rawPolicyRevision = try container.decodeIfPresent(Int.self, forKey: .policyRevision)
        policyRevision = rawPolicyRevision.flatMap { $0 >= 0 ? $0 : nil }
        let rawAwayDayIndices = try container.decodeIfPresent([Int].self, forKey: .awayDayIndices)
        awayDayIndices = rawAwayDayIndices.map(Self.normalizedAwayDayIndices)

        let audienceByMealId = Dictionary(uniqueKeysWithValues: mealsSnapshot.map { ($0.id, $0.audience) })
        let normalizedPlan = decodedPlan.map { decodedEntry in
            guard
                !decodedEntry.hasMealTrack,
                decodedEntry.entry.mealType == .breakfast,
                let mealId = decodedEntry.entry.mealId,
                audienceByMealId[mealId] == .adult
            else {
                return decodedEntry.entry
            }

            return MealPlanEntry(
                dayIndex: decodedEntry.entry.dayIndex,
                mealTrack: .adult,
                mealType: decodedEntry.entry.mealType,
                mealId: decodedEntry.entry.mealId,
                mealName: decodedEntry.entry.mealName
            )
        }
        // A prior iOS release defaulted every missing meal_track to family and then
        // persisted that corrupted session back into the shared cache. Repair that
        // recognizable legacy shape as well: two family breakfasts for a day where
        // exactly one referenced meal is explicitly adult-audience.
        plan = Self.repairLegacyBreakfastTracks(
            normalizedPlan,
            audienceByMealId: audienceByMealId
        )
    }

    public func withWeekMetadata(
        weekStart: String?,
        policyRevision: Int? = nil,
        awayDayIndices: [Int]? = nil
    ) -> MealPlanSession {
        MealPlanSession(
            id: id,
            plan: plan,
            mealsSnapshot: mealsSnapshot,
            history: history,
            isFinalized: isFinalized,
            createdAt: createdAt,
            updatedAt: updatedAt,
            weekStart: weekStart ?? self.weekStart,
            policyRevision: policyRevision ?? self.policyRevision,
            awayDayIndices: awayDayIndices ?? self.awayDayIndices
        )
    }

    /// Resolves which Monday-through-Sunday week this session belongs to.
    ///
    /// Server `week_start` metadata wins, then a week captured with the cache
    /// envelope. Legacy responses without either metadata use the session's own
    /// update date; they are never rebound to the current Monday.
    public func resolvedWeekStart(
        cachedWeekStart: String? = nil,
        calendar: Calendar = .current
    ) -> String? {
        if let weekStart { return weekStart }
        if let cachedWeekStart, MealPlanWeekDate.isValidMonday(cachedWeekStart) {
            return cachedWeekStart
        }
        return MealPlanWeekDate.weekStart(for: updatedAt, calendar: calendar)
    }

    private static func normalizedAwayDayIndices(_ indices: [Int]) -> [Int] {
        Array(Set(indices.filter { (0...6).contains($0) })).sorted()
    }

    private static func repairLegacyBreakfastTracks(
        _ entries: [MealPlanEntry],
        audienceByMealId: [String: MealAudience]
    ) -> [MealPlanEntry] {
        let adultBreakfastDays = Set(entries.compactMap { entry -> Int? in
            guard entry.mealType == .breakfast,
                  entry.mealTrack == .family,
                  let mealId = entry.mealId,
                  audienceByMealId[mealId] == .adult,
                  entries.filter({ $0.dayIndex == entry.dayIndex && $0.mealType == .breakfast && $0.mealTrack == .family }).count > 1,
                  !entries.contains(where: { $0.dayIndex == entry.dayIndex && $0.mealType == .breakfast && $0.mealTrack == .adult })
            else { return nil }
            return entry.dayIndex
        })

        return entries.map { entry in
            guard adultBreakfastDays.contains(entry.dayIndex),
                  entry.mealType == .breakfast,
                  entry.mealTrack == .family,
                  let mealId = entry.mealId,
                  audienceByMealId[mealId] == .adult
            else { return entry }

            return MealPlanEntry(
                dayIndex: entry.dayIndex,
                mealTrack: .adult,
                mealType: entry.mealType,
                mealId: entry.mealId,
                mealName: entry.mealName
            )
        }
    }
}

/// Preserves whether older cached or server payloads actually included the meal track.
/// This lets session decoding repair only legacy adult breakfast entries while honoring
/// explicit track values returned by the current API.
private struct DecodedMealPlanEntry: Decodable {
    let entry: MealPlanEntry
    let hasMealTrack: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: MealPlanEntry.CodingKeys.self)
        hasMealTrack = container.contains(.mealTrack)
        entry = try MealPlanEntry(from: decoder)
    }
}

/// Response from POST /mealplans/generate
public struct GenerateMealPlanResponse: Codable, Sendable {
    public let sessionId: String
    public let plan: [MealPlanEntry]
    public let weekStart: String?
    public let policyRevision: Int?
    public let awayDayIndices: [Int]?

    public enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case plan
        case weekStart = "week_start"
        case policyRevision = "policy_revision"
        case awayDayIndices = "away_day_indices"
    }

    public init(
        sessionId: String,
        plan: [MealPlanEntry],
        weekStart: String? = nil,
        policyRevision: Int? = nil,
        awayDayIndices: [Int]? = nil
    ) {
        self.sessionId = sessionId
        self.plan = plan
        self.weekStart = weekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        self.policyRevision = policyRevision.flatMap { $0 >= 0 ? $0 : nil }
        self.awayDayIndices = awayDayIndices.map { Array(Set($0.filter((0...6).contains))).sorted() }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        plan = try container.decode([MealPlanEntry].self, forKey: .plan)
        let rawWeekStart = try container.decodeIfPresent(String.self, forKey: .weekStart)
        weekStart = rawWeekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        let rawPolicyRevision = try container.decodeIfPresent(Int.self, forKey: .policyRevision)
        policyRevision = rawPolicyRevision.flatMap { $0 >= 0 ? $0 : nil }
        let rawAwayDayIndices = try container.decodeIfPresent([Int].self, forKey: .awayDayIndices)
        awayDayIndices = rawAwayDayIndices.map { Array(Set($0.filter((0...6).contains))).sorted() }
    }
}

/// Response from POST /mealplans/:id/critique
public struct CritiqueMealPlanResponse: Codable, Sendable {
    public let plan: [MealPlanEntry]
    public let explanation: String
    public let operations: [CritiqueOperation]
    public let errors: [String]
    public let outcome: String?
    public let weekStart: String?
    public let policyRevision: Int?
    public let awayDayIndices: [Int]?

    public enum CodingKeys: String, CodingKey {
        case plan, explanation, operations, errors, outcome
        case weekStart = "week_start"
        case policyRevision = "policy_revision"
        case awayDayIndices = "away_day_indices"
    }

    public init(
        plan: [MealPlanEntry],
        explanation: String,
        operations: [CritiqueOperation],
        errors: [String],
        outcome: String? = nil,
        weekStart: String? = nil,
        policyRevision: Int? = nil,
        awayDayIndices: [Int]? = nil
    ) {
        self.plan = plan
        self.explanation = explanation
        self.operations = operations
        self.errors = errors
        self.outcome = outcome
        self.weekStart = weekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        self.policyRevision = policyRevision.flatMap { $0 >= 0 ? $0 : nil }
        self.awayDayIndices = awayDayIndices.map { Array(Set($0.filter((0...6).contains))).sorted() }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        plan = try container.decode([MealPlanEntry].self, forKey: .plan)
        explanation = try container.decode(String.self, forKey: .explanation)
        operations = try container.decode([CritiqueOperation].self, forKey: .operations)
        errors = try container.decode([String].self, forKey: .errors)
        outcome = try container.decodeIfPresent(String.self, forKey: .outcome)
        let rawWeekStart = try container.decodeIfPresent(String.self, forKey: .weekStart)
        weekStart = rawWeekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        let rawPolicyRevision = try container.decodeIfPresent(Int.self, forKey: .policyRevision)
        policyRevision = rawPolicyRevision.flatMap { $0 >= 0 ? $0 : nil }
        let rawAwayDayIndices = try container.decodeIfPresent([Int].self, forKey: .awayDayIndices)
        awayDayIndices = rawAwayDayIndices.map { Array(Set($0.filter((0...6).contains))).sorted() }
    }
}

/// Response from POST /mealplans/:id/finalize
public struct FinalizeMealPlanResponse: Codable, Sendable {
    public let finalized: Bool
    public let weekStart: String?
    public let policyRevision: Int?
    public let awayDayIndices: [Int]?

    public enum CodingKeys: String, CodingKey {
        case finalized
        case weekStart = "week_start"
        case policyRevision = "policy_revision"
        case awayDayIndices = "away_day_indices"
    }

    public init(
        finalized: Bool,
        weekStart: String? = nil,
        policyRevision: Int? = nil,
        awayDayIndices: [Int]? = nil
    ) {
        self.finalized = finalized
        self.weekStart = weekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        self.policyRevision = policyRevision.flatMap { $0 >= 0 ? $0 : nil }
        self.awayDayIndices = awayDayIndices.map { Array(Set($0.filter((0...6).contains))).sorted() }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        finalized = try container.decode(Bool.self, forKey: .finalized)
        let rawWeekStart = try container.decodeIfPresent(String.self, forKey: .weekStart)
        weekStart = rawWeekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        let rawPolicyRevision = try container.decodeIfPresent(Int.self, forKey: .policyRevision)
        policyRevision = rawPolicyRevision.flatMap { $0 >= 0 ? $0 : nil }
        let rawAwayDayIndices = try container.decodeIfPresent([Int].self, forKey: .awayDayIndices)
        awayDayIndices = rawAwayDayIndices.map { Array(Set($0.filter((0...6).contains))).sorted() }
    }
}

// MARK: - Mock Data

public extension MealPlanSession {
    static let mockSession: MealPlanSession = {
        let meals = Meal.mockMeals
        let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        var plan: [MealPlanEntry] = []

        for dayIndex in 0..<7 {
            plan.append(MealPlanEntry(dayIndex: dayIndex, mealType: .breakfast, mealId: "mock-meal-1", mealName: "Scrambled Eggs"))
            plan.append(MealPlanEntry(dayIndex: dayIndex, mealTrack: .adult, mealType: .breakfast, mealId: "mock-meal-5", mealName: "Protein Oats"))
            plan.append(MealPlanEntry(dayIndex: dayIndex, mealType: .lunch, mealId: "mock-meal-2", mealName: "Chicken Caesar Salad"))
            plan.append(MealPlanEntry(dayIndex: dayIndex, mealType: .dinner, mealId: "mock-meal-3", mealName: "Salmon with Rice"))
        }

        return MealPlanSession(
            id: "mock-session-1",
            plan: plan,
            mealsSnapshot: meals,
            history: [
                ConversationMessage(role: .user, content: "Swap Monday dinner for something with red meat"),
                ConversationMessage(
                    role: .assistant,
                    content: "I've swapped Monday dinner to Steak and Potatoes.",
                    operations: [
                        CritiqueOperation(dayIndex: 0, mealType: .dinner, newMealId: "mock-meal-4")
                    ]
                ),
            ],
            isFinalized: false,
            createdAt: Date(),
            updatedAt: Date(),
            weekStart: MealPlanWeekDate.currentWeekStart(for: Date(), calendar: .current),
            policyRevision: 0,
            awayDayIndices: []
        )
    }()
}
