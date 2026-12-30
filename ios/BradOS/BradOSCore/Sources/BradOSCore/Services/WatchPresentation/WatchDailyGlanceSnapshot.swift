import Foundation

/// Phone-sourced, date-scoped daily metrics shown by the Watch step complication.
public enum WatchCompletionState: String, Codable, Equatable, Sendable {
    case completed
    case notCompleted = "not_completed"
    case unavailable
}

public struct WatchDailyGlanceSnapshot: Codable, Equatable, Sendable {
    public let localDate: String
    public let recoveryPercent: Int?
    public let sleepMinutes: Int?
    public let liftCompletion: WatchCompletionState
    public let stretchCompletion: WatchCompletionState

    private enum CodingKeys: String, CodingKey {
        case localDate
        case recoveryPercent
        case sleepMinutes
        case liftCompletion
        case stretchCompletion
    }

    public init(
        localDate: String,
        recoveryPercent: Int? = nil,
        sleepMinutes: Int? = nil,
        liftCompletion: WatchCompletionState = .unavailable,
        stretchCompletion: WatchCompletionState = .unavailable
    ) {
        self.localDate = WatchLocalDate.isValid(localDate) ? localDate : ""
        self.recoveryPercent = recoveryPercent.map { min(100, max(0, $0)) }
        if let sleepMinutes, sleepMinutes > 0 {
            self.sleepMinutes = min(sleepMinutes, 24 * 60)
        } else {
            self.sleepMinutes = nil
        }
        self.liftCompletion = liftCompletion
        self.stretchCompletion = stretchCompletion
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let localDate = try values.decodeIfPresent(String.self, forKey: .localDate) ?? ""
        let recovery = try values.decodeIfPresent(Int.self, forKey: .recoveryPercent)
        let sleep = try values.decodeIfPresent(Int.self, forKey: .sleepMinutes)
        let lift = try values.decodeIfPresent(WatchCompletionState.self, forKey: .liftCompletion) ?? .unavailable
        let stretch = try values.decodeIfPresent(WatchCompletionState.self, forKey: .stretchCompletion) ?? .unavailable
        self.init(
            localDate: localDate,
            recoveryPercent: recovery,
            sleepMinutes: sleep,
            liftCompletion: lift,
            stretchCompletion: stretch
        )
    }

    public func matches(localDate: String) -> Bool {
        !self.localDate.isEmpty && self.localDate == localDate
    }

    public var hasAnyData: Bool {
        recoveryPercent != nil
            || sleepMinutes != nil
            || liftCompletion != .unavailable
            || stretchCompletion != .unavailable
    }
}
