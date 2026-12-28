import Foundation

/// Writer-eligibility state for the Health Sync surface. Server enrollment
/// alone never makes a fresh device an active writer; consent/take-over is
/// required before this phone can upload.
public enum HealthHistorySyncMode: Equatable, Sendable {
    case setup
    case freshDeviceTakeover
    case activeWriter
    case staleWriter
    case deletionPending
}

public enum HealthHistoryPresentation {
    public static func mode(
        local: HealthHistorySyncState,
        server: HealthHistorySyncStatus?
    ) -> HealthHistorySyncMode {
        if local.deletionPending {
            return .deletionPending
        }
        if local.requiresReenrollment {
            return .staleWriter
        }
        if local.enrolled && local.generation > 0 {
            if let server, server.generation > local.generation {
                return .staleWriter
            }
            if local.enabled {
                return .activeWriter
            }
        }
        if server?.enrolled == true && server?.enabled == true {
            return .freshDeviceTakeover
        }
        return .setup
    }
}
