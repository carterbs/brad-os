import Foundation

/// State of the Health access setup request. This never reports read permission:
/// HealthKit does not expose whether an app may read a particular type.
public enum HealthDataSetupStatus: Equatable {
    case unknown
    case setupNeeded
    case requestCompleted
    case unavailable
}

/// Result of a history API read. An empty successful response is distinct from a failed read.
public enum HealthDataLoadStatus: Equatable {
    case idle
    case loading
    case empty
    case loaded
    case failed
}

public enum HealthSyncMetric: String, CaseIterable, Hashable {
    case recovery
    case weight
    case hrv
    case rhr
    case sleep

    public var title: String {
        switch self {
        case .recovery: "Recovery"
        case .weight: "Weight"
        case .hrv: "HRV"
        case .rhr: "RHR"
        case .sleep: "Sleep"
        }
    }
}

public enum HealthSyncFailureStage: Equatable {
    case query
    case history
    case upload
}

/// Observable result for one Health data type.
public enum HealthSyncOutcome: Equatable {
    case noVisibleSamples
    case upToDate
    case synced(count: Int)
    case unavailable
    case setupNeeded
    case failed(HealthSyncFailureStage)

    public var isProblem: Bool {
        switch self {
        case .unavailable, .setupNeeded, .failed:
            true
        case .noVisibleSamples, .upToDate, .synced:
            false
        }
    }

    public var statusText: String {
        switch self {
        case .noVisibleSamples:
            "No visible samples"
        case .upToDate:
            "Already up to date"
        case .synced(let count):
            "Synced \(count) new \(count == 1 ? "entry" : "entries")"
        case .unavailable:
            "Health data is unavailable on this device"
        case .setupNeeded:
            "Health access setup is needed"
        case .failed(.query):
            "Health data query failed"
        case .failed(.history):
            "Existing history could not be loaded"
        case .failed(.upload):
            "Upload failed"
        }
    }

    /// Classifies only observable sample and upload counts; it does not infer permissions.
    public static func successfulRead(
        sampleCount: Int,
        newEntryCount: Int,
        uploadedCount: Int = 0
    ) -> HealthSyncOutcome {
        guard sampleCount > 0 else { return .noVisibleSamples }
        guard newEntryCount > 0 else { return .upToDate }
        return .synced(count: uploadedCount)
    }
}

/// Per-metric results from a manual, foreground, or background sync.
public struct HealthSyncReport: Equatable {
    public let recovery: HealthSyncOutcome?
    public let weight: HealthSyncOutcome?
    public let hrv: HealthSyncOutcome?
    public let rhr: HealthSyncOutcome?
    public let sleep: HealthSyncOutcome?

    public init(
        recovery: HealthSyncOutcome? = nil,
        weight: HealthSyncOutcome? = nil,
        hrv: HealthSyncOutcome? = nil,
        rhr: HealthSyncOutcome? = nil,
        sleep: HealthSyncOutcome? = nil
    ) {
        self.recovery = recovery
        self.weight = weight
        self.hrv = hrv
        self.rhr = rhr
        self.sleep = sleep
    }

    public func outcome(for metric: HealthSyncMetric) -> HealthSyncOutcome? {
        switch metric {
        case .recovery: recovery
        case .weight: weight
        case .hrv: hrv
        case .rhr: rhr
        case .sleep: sleep
        }
    }

    public var hasAnyOutcome: Bool {
        HealthSyncMetric.allCases.contains { outcome(for: $0) != nil }
    }

    public var hasProblems: Bool {
        HealthSyncMetric.allCases.contains { outcome(for: $0)?.isProblem == true }
    }

    /// A partial failure must remain eligible for the next foreground retry.
    public var canAdvanceLastSync: Bool {
        hasAnyOutcome && !hasProblems
    }

    public var summary: String {
        HealthSyncMetric.allCases.compactMap { metric in
            outcome(for: metric).map { "\(metric.title): \($0.statusText)" }
        }.joined(separator: " · ")
    }

    public func localIssue(
        for metric: HealthSyncMetric,
        setupStatus: HealthDataSetupStatus? = nil
    ) -> String? {
        guard let outcome = outcome(for: metric), outcome.isProblem else { return nil }
        if outcome == .setupNeeded && setupStatus == .requestCompleted {
            return nil
        }
        return "\(metric.title) sync: \(outcome.statusText)"
    }
}
