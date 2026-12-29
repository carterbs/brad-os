import Foundation
import BradOSCore

final class HealthHistoryAPITransport: HealthHistoryTransport, @unchecked Sendable {
    private let client: any HealthHistoryAPIProviding

    init(client: any HealthHistoryAPIProviding = APIClient.shared) {
        self.client = client
    }

    func enroll(reportingTimeZone: String) async throws -> HealthHistoryEnrollment {
        do {
            return try await client.enrollHealthHistory(reportingTimeZone: reportingTimeZone)
        } catch {
            throw Self.map(error)
        }
    }

    func commit(_ request: HealthHistoryBatchRequest) async throws -> HealthHistoryBatchResponse {
        do {
            return try await client.commitHealthHistoryBatch(request)
        } catch {
            throw Self.map(error)
        }
    }

    func storedOvernightVitals(startDay: String, endDay: String) async throws -> [OvernightVitalsRecord] {
        do {
            var items: [OvernightVitalsRecord] = []
            var cursor: String?
            repeat {
                let page = try await client.getHealthHistoryOvernightVitals(
                    start: startDay, end: endDay, cursor: cursor, limit: 64
                )
                items.append(contentsOf: page.items)
                cursor = page.nextCursor
            } while cursor != nil
            return items
        } catch {
            throw Self.map(error)
        }
    }

    func disconnect(generation: Int) async throws -> HealthHistorySyncStatus {
        do {
            return try await client.disconnectHealthHistory(generation: generation)
        } catch {
            throw Self.map(error)
        }
    }

    func deleteData(generation: Int) async throws -> HealthHistoryDeleteResult {
        do {
            return try await client.deleteHealthHistoryData(generation: generation)
        } catch {
            throw Self.map(error)
        }
    }

    static func map(_ error: Error) -> HealthHistoryTransportError {
        guard let apiError = error as? APIError else {
            return .network(error.localizedDescription)
        }
        switch apiError.code {
        case .healthSyncNotConfigured:
            return .notConfigured
        case .forbidden:
            return .unauthorized
        case .staleGeneration:
            return .staleGeneration
        case .deletionPending:
            return .deletionPending
        case .notEnrolled:
            return .notEnrolled
        case .conflict:
            return .conflict(apiError.message)
        case .networkError:
            return .network(apiError.message)
        case .internalError, .decodingError, .unknown, .notFound, .validationError, .payloadTooLarge,
             .reportingTimeZoneMismatch, .mealPlanningPaused, .vacationPolicyConflict,
             .weekInPast, .sessionConflict, .vacationUnavailable:
            if apiError.statusCode == 503 { return .notConfigured }
            if apiError.statusCode == 401 || apiError.statusCode == 403 { return .unauthorized }
            if apiError.statusCode == 409 { return .conflict(apiError.message) }
            return .server(apiError.message)
        }
    }
}
