import Foundation

/// Connection state for the server-side Intervals.icu calendar read.
public enum IntervalsCalendarStatus: String, Codable, Sendable {
    case connected
    case notConfigured = "not_configured"
    case unauthorized
    case forbidden
    case unavailable
}

/// A planned Intervals.icu ride. It is intent until linked to a canonical BradOS ride.
public struct IntervalsPlannedRide: Identifiable, Codable, Hashable, Sendable {
    public var id: String { providerId }
    public let providerId: String
    public let date: String
    public let title: String
    public let activityType: String
    public let durationMinutes: Int?
    public var confirmedActivityId: String?

    public init(
        providerId: String,
        date: String,
        title: String,
        activityType: String,
        durationMinutes: Int? = nil,
        confirmedActivityId: String? = nil
    ) {
        self.providerId = providerId
        self.date = date
        self.title = title
        self.activityType = activityType
        self.durationMinutes = durationMinutes
        self.confirmedActivityId = confirmedActivityId
    }
}

public struct IntervalsPlannedRidesResponse: Codable, Sendable {
    public let status: IntervalsCalendarStatus
    public var events: [IntervalsPlannedRide]
    public let lastSuccessfulAt: Date?
    public let isStale: Bool
    public let message: String

    public init(
        status: IntervalsCalendarStatus,
        events: [IntervalsPlannedRide],
        lastSuccessfulAt: Date?,
        isStale: Bool,
        message: String
    ) {
        self.status = status
        self.events = events
        self.lastSuccessfulAt = lastSuccessfulAt
        self.isStale = isStale
        self.message = message
    }
}
