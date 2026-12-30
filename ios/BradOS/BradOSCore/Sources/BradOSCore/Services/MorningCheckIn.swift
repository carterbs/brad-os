import Foundation

/// The phone snapshots the score before the survey. The Watch never displays it while asking.
public struct MorningPrompt: Codable, Equatable, Sendable {
    public static let key = "morningPrompt.v1"
    public let date: String
    public let wake: Date
    public let score: Int?

    public static func day(_ now: Date, calendar: Calendar = .current) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func make(
        lastSleep: Date?, hours: Double, score: Int?, now: Date, calendar: Calendar = .current
    ) -> Self? {
        guard let lastSleep, hours >= 3, lastSleep <= now,
              (4..<12).contains(calendar.component(.hour, from: lastSleep)) else { return nil }
        let prompt = Self(date: day(lastSleep, calendar: calendar), wake: lastSleep, score: score)
        return prompt.isCurrent(at: now, calendar: calendar) ? prompt : nil
    }

    public func isCurrent(at now: Date, calendar: Calendar = .current) -> Bool {
        date == Self.day(now, calendar: calendar) && (4..<12).contains(calendar.component(.hour, from: now))
    }
}

public struct MorningRating: Codable, Equatable, Sendable {
    public static let key = "morningRating.v1"

    public enum Level: Int, Codable, CaseIterable, Sendable {
        case exhausted = 1
        case tired
        case okay
        case good
        case excellent
    }

    public let date: String
    public let rating: Level
    public let answeredAt: String
    public let morningScore: Int?
}
