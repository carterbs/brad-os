import CryptoKit
import Foundation

public struct HealthExplorerScope: Equatable, Hashable, Sendable {
    public let installationIdentifier: String
    public let apiEnvironment: String

    public init(installationIdentifier: String, apiEnvironment: String) {
        self.installationIdentifier = installationIdentifier
        self.apiEnvironment = apiEnvironment
    }

    public var storageToken: String {
        let input = "\(installationIdentifier)\n\(apiEnvironment)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func current(
        userDefaults: any UserDefaultsProtocol = UserDefaults.standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> HealthExplorerScope {
        let key = "brados.health.installation-identifier"
        let installationIdentifier: String
        if let stored = userDefaults.string(forKey: key),
           UUID(uuidString: stored) != nil {
            installationIdentifier = stored.lowercased()
        } else {
            let generated = UUID().uuidString.lowercased()
            userDefaults.set(generated, forKey: key)
            installationIdentifier = generated
        }
        #if DEBUG
        let buildEnvironment = "debug"
        #else
        let buildEnvironment = "production"
        #endif
        let environmentValue = environment["BRAD_OS_API_URL"]
            ?? environment["BRAD_OS_API_ENV"]
            ?? buildEnvironment
        return HealthExplorerScope(
            installationIdentifier: installationIdentifier,
            apiEnvironment: environmentValue
        )
    }
}

@MainActor
@Observable
public final class HealthPinStore {
    public static let defaultPins: [HealthMetricID] = [
        .weight,
        .sleep,
        .hrv,
        .restingHeartRate,
    ]

    private struct StoredPins: Codable {
        let version: Int
        let pins: [HealthMetricID]
    }

    private static let storageVersion = 1

    public let scope: HealthExplorerScope
    public private(set) var pins: [HealthMetricID]

    private let userDefaults: any UserDefaultsProtocol
    private let storageKey: String

    public init(
        scope: HealthExplorerScope,
        userDefaults: any UserDefaultsProtocol = UserDefaults.standard,
        keyPrefix: String = "brados.health.pins"
    ) {
        self.scope = scope
        self.userDefaults = userDefaults
        self.storageKey = "\(keyPrefix).\(scope.storageToken)"
        self.pins = Self.loadPins(userDefaults: userDefaults, key: storageKey)
    }

    public func setPins(_ values: [HealthMetricID]) {
        let normalized = Self.normalized(values)
        guard normalized != pins else { return }
        pins = normalized
        persist()
    }

    public func addPin(_ metric: HealthMetricID) {
        guard metric.isPinnable, !pins.contains(metric) else { return }
        setPins(pins + [metric])
    }

    public func removePin(_ metric: HealthMetricID) {
        guard pins.contains(metric) else { return }
        setPins(pins.filter { $0 != metric })
    }

    public func togglePin(_ metric: HealthMetricID) {
        if pins.contains(metric) {
            removePin(metric)
        } else {
            addPin(metric)
        }
    }

    public func movePin(_ metric: HealthMetricID, to index: Int) {
        guard let currentIndex = pins.firstIndex(of: metric) else { return }
        var updated = pins
        let item = updated.remove(at: currentIndex)
        updated.insert(item, at: min(max(index, 0), updated.count))
        setPins(updated)
    }

    public func movePin(fromOffsets: IndexSet, toOffset: Int) {
        guard !fromOffsets.isEmpty else { return }
        let maxOffset = pins.count
        let validOffsets = fromOffsets.filter { $0 >= 0 && $0 < maxOffset }
        guard !validOffsets.isEmpty else { return }
        let moving = validOffsets.sorted().map { pins[$0] }
        let movingSet = Set(validOffsets)
        var remaining = pins.enumerated()
            .filter { !movingSet.contains($0.offset) }
            .map(\.element)
        let removedBeforeDestination = validOffsets.filter { $0 < toOffset }.count
        let destination = min(max(toOffset - removedBeforeDestination, 0), remaining.count)
        remaining.insert(contentsOf: moving, at: destination)
        setPins(remaining)
    }

    public func resetToDefaults() {
        setPins(Self.defaultPins)
    }

    private func persist() {
        let stored = StoredPins(version: Self.storageVersion, pins: pins)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        userDefaults.set(data, forKey: storageKey)
    }

    private static func normalized(_ pins: [HealthMetricID]) -> [HealthMetricID] {
        var seen = Set<HealthMetricID>()
        return pins.filter { $0.isPinnable && seen.insert($0).inserted }
    }

    private static func loadPins(
        userDefaults: any UserDefaultsProtocol,
        key: String
    ) -> [HealthMetricID] {
        guard let data = userDefaults.data(forKey: key) else {
            return defaultPins
        }
        guard let stored = try? JSONDecoder().decode(StoredPins.self, from: data),
              stored.version == storageVersion else {
            return defaultPins
        }
        return normalized(stored.pins)
    }
}
