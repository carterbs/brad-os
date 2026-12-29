import BradOSCore

struct HealthPinEditorState: Equatable {
    static let availableMetrics = HealthMetricID.allCases.filter(\.isPinnable)

    private(set) var pins: [HealthMetricID]

    init(pins: [HealthMetricID]) {
        self.pins = Self.normalized(pins)
    }

    var unpinnedMetrics: [HealthMetricID] {
        Self.availableMetrics.filter { !pins.contains($0) }
    }

    func canMoveUp(_ metric: HealthMetricID) -> Bool {
        guard let index = pins.firstIndex(of: metric) else { return false }
        return index > 0
    }

    func canMoveDown(_ metric: HealthMetricID) -> Bool {
        guard let index = pins.firstIndex(of: metric) else { return false }
        return index < pins.count - 1
    }

    mutating func add(_ metric: HealthMetricID) {
        guard metric.isPinnable, !pins.contains(metric) else { return }
        pins.append(metric)
    }

    mutating func remove(_ metric: HealthMetricID) {
        pins.removeAll { $0 == metric }
    }

    mutating func moveUp(_ metric: HealthMetricID) {
        guard let index = pins.firstIndex(of: metric), index > 0 else { return }
        pins.swapAt(index, index - 1)
    }

    mutating func moveDown(_ metric: HealthMetricID) {
        guard let index = pins.firstIndex(of: metric), index < pins.count - 1 else { return }
        pins.swapAt(index, index + 1)
    }

    mutating func setPins(_ values: [HealthMetricID]) {
        pins = Self.normalized(values)
    }

    private static func normalized(_ values: [HealthMetricID]) -> [HealthMetricID] {
        var seen = Set<HealthMetricID>()
        return values.filter { $0.isPinnable && seen.insert($0).inserted }
    }
}
