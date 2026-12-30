import Foundation
import SwiftUI

// MARK: - Health Metric Configuration

/// Defines all metric-specific behavior and appearance for HRV/RHR-style metrics
public enum HealthMetric {
    case hrv
    case rhr
    case bodyFat
    case leanMass
    case vo2Max
    case hrRecovery
    case respiratoryRate
    case wristTemperature

    public var isAppleHealthHistoryMetric: Bool {
        switch self {
        case .hrv, .rhr: return false
        default: return true
        }
    }

    public var navigationTitle: String {
        switch self {
        case .hrv: return "HRV History"
        case .rhr: return "RHR History"
        case .bodyFat: return "Body Fat History"
        case .leanMass: return "Lean Mass History"
        case .vo2Max: return "Cardio Fitness"
        case .hrRecovery: return "Heart-Rate Recovery"
        case .respiratoryRate: return "Respiratory Rate"
        case .wristTemperature: return "Wrist Temperature"
        }
    }

    public var currentSectionTitle: String {
        switch self {
        case .hrv: return "Current HRV"
        case .rhr: return "Current RHR"
        case .bodyFat: return "Latest Body Fat"
        case .leanMass: return "Latest Lean Mass"
        case .vo2Max: return "Latest Cardio Fitness"
        case .hrRecovery: return "Latest HR Recovery"
        case .respiratoryRate: return "Latest Overnight Respiratory Rate"
        case .wristTemperature: return "Latest Overnight Wrist Temperature"
        }
    }

    public var trendTitle: String {
        switch self {
        case .hrv: return "HRV Trend"
        case .rhr: return "RHR Trend"
        case .bodyFat: return "Body Fat Trend"
        case .leanMass: return "Lean Mass Trend"
        case .vo2Max: return "Cardio Fitness Trend"
        case .hrRecovery: return "HR Recovery Trend"
        case .respiratoryRate: return "Respiratory Rate Trend"
        case .wristTemperature: return "Wrist Temperature Trend"
        }
    }

    public var icon: String {
        switch self {
        case .hrv: return "waveform.path.ecg"
        case .rhr: return "heart.fill"
        case .bodyFat: return "percent"
        case .leanMass: return "figure.stand"
        case .vo2Max: return "lungs.fill"
        case .hrRecovery: return "heart.circle.fill"
        case .respiratoryRate: return "wind"
        case .wristTemperature: return "thermometer.medium"
        }
    }

    public var color: Color {
        switch self {
        case .hrv: return ThemeColors.lifting
        case .rhr: return Color.red
        case .bodyFat: return ThemeColors.lifting
        case .leanMass: return ThemeColors.stretch
        case .vo2Max: return ThemeColors.cycling
        case .hrRecovery: return Color.red
        case .respiratoryRate: return ThemeColors.meditation
        case .wristTemperature: return ThemeColors.mealPlan
        }
    }

    public var unit: String {
        switch self {
        case .hrv: return "ms"
        case .rhr: return "bpm"
        case .bodyFat: return "%"
        case .leanMass: return "kg"
        case .vo2Max: return "mL/kg/min"
        case .hrRecovery: return "bpm"
        case .respiratoryRate: return "breaths/min"
        case .wristTemperature: return "°C"
        }
    }

    public var precision: Int {
        switch self {
        case .hrv, .rhr, .hrRecovery: return 0
        case .bodyFat, .leanMass, .vo2Max, .respiratoryRate, .wristTemperature: return 1
        }
    }

    public var noDataText: String {
        switch self {
        case .hrv: return "No HRV data"
        case .rhr: return "No RHR data"
        case .bodyFat: return "No body-fat readings"
        case .leanMass: return "No lean-mass readings"
        case .vo2Max: return "No cardio fitness readings"
        case .hrRecovery: return "No heart-rate recovery readings"
        case .respiratoryRate: return "No overnight respiratory readings"
        case .wristTemperature: return "No overnight wrist-temperature readings"
        }
    }

    public var chartLabel: String {
        switch self {
        case .hrv: return "HRV"
        case .rhr: return "RHR"
        case .bodyFat: return "Body fat"
        case .leanMass: return "Lean mass"
        case .vo2Max: return "VO₂ max"
        case .hrRecovery: return "HR recovery"
        case .respiratoryRate: return "Respiratory rate"
        case .wristTemperature: return "Wrist temperature"
        }
    }

    /// Whether the icon appears before the value text
    public var iconBeforeValue: Bool {
        switch self {
        case .hrv: return false
        case .rhr, .bodyFat, .leanMass, .vo2Max, .hrRecovery, .respiratoryRate, .wristTemperature: return true
        }
    }

    public var errorMessage: String {
        switch self {
        case .hrv: return "Failed to load HRV history"
        case .rhr: return "Failed to load RHR history"
        case .bodyFat: return "Failed to load body-fat history"
        case .leanMass: return "Failed to load lean-mass history"
        case .vo2Max: return "Failed to load cardio fitness history"
        case .hrRecovery: return "Failed to load heart-rate recovery history"
        case .respiratoryRate: return "Failed to load respiratory-rate history"
        case .wristTemperature: return "Failed to load wrist-temperature history"
        }
    }

    public var defaultYRange: (min: Double, max: Double) {
        switch self {
        case .hrv: return (20, 60)
        case .rhr: return (50, 80)
        case .bodyFat: return (5, 40)
        case .leanMass: return (30, 90)
        case .vo2Max: return (20, 65)
        case .hrRecovery: return (5, 60)
        case .respiratoryRate: return (8, 22)
        case .wristTemperature: return (34, 37.5)
        }
    }
}

// MARK: - Generic Health Metric ViewModel (replaces HRVHistoryViewModel & RHRHistoryViewModel)

@MainActor
@Observable
public class HealthMetricHistoryViewModel {

    public let metric: HealthMetric

    // MARK: - State

    public var allHistory: [HealthMetricChartPoint] = []
    public var allSmoothedHistory: [HealthMetricChartPoint] = []
    public var selectedRange: HealthChartRange = .sixMonths
    public var isLoading = false
    public var error: String?
    public private(set) var loadStatus: HealthDataLoadStatus = .idle
    public var trendSlope: Double?
    public var measurementRecords: [DiscreteMeasurementRecord] = []
    public var overnightRecords: [OvernightVitalsRecord] = []

    private let apiClient: any APIClientProtocol
    private let historyClient: (any HealthHistoryAPIProviding)?

    public init(
        _ metric: HealthMetric,
        apiClient: any APIClientProtocol,
        historyClient: (any HealthHistoryAPIProviding)? = nil
    ) {
        self.metric = metric
        self.apiClient = apiClient
        self.historyClient = historyClient ?? (apiClient as? any HealthHistoryAPIProviding)
    }

    // MARK: - Computed

    public var history: [HealthMetricChartPoint] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -selectedRange.days, to: Date()) ?? Date()
        return allHistory.filter { $0.date >= cutoff }
    }

    public var smoothedHistory: [HealthMetricChartPoint] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -selectedRange.days, to: Date()) ?? Date()
        return allSmoothedHistory.filter { $0.date >= cutoff }
    }

    public var currentValue: Double? {
        allHistory.last?.value
    }

    public var projectedTrendPoints: [HealthMetricChartPoint] {
        guard let slope = trendSlope,
              let lastPoint = allSmoothedHistory.last,
              abs(slope) > 0.001 else { return [] }

        var points = [HealthMetricChartPoint(date: lastPoint.date, value: lastPoint.value)]
        for day in 1...14 {
            guard let date = Calendar.current.date(byAdding: .day, value: day, to: lastPoint.date) else { continue }
            points.append(HealthMetricChartPoint(date: date, value: lastPoint.value + slope * Double(day)))
        }
        return points
    }

    public var chartYDomain: ClosedRange<Double> {
        let allValues = history.map(\.value) + projectedTrendPoints.map(\.value)
        let minVal = allValues.min() ?? metric.defaultYRange.min
        let maxVal = allValues.max() ?? metric.defaultYRange.max
        let padding = max((maxVal - minVal) * 0.1, 2)
        return (minVal - padding)...(maxVal + padding)
    }

    // MARK: - Loading

    public func loadData() async {
        isLoading = true
        loadStatus = .loading
        error = nil
        defer { isLoading = false }

        do {
            let rawPoints: [(dateString: String, value: Double)]
            switch metric {
            case .hrv:
                let entries = try await apiClient.getHRVHistory(days: 365)
                rawPoints = entries.map { ($0.date, $0.avgMs) }
            case .rhr:
                let entries = try await apiClient.getRHRHistory(days: 365)
                rawPoints = entries.map { ($0.date, $0.avgBpm) }
            case .bodyFat, .leanMass, .vo2Max, .hrRecovery:
                guard let historyClient else { throw APIError.network(URLError(.unsupportedURL)) }
                let recordType: DiscreteMeasurementType
                switch metric {
                case .bodyFat: recordType = .bodyFatPercentage
                case .leanMass: recordType = .leanBodyMassKg
                case .vo2Max: recordType = .vo2Max
                default: recordType = .heartRateRecoveryOneMinute
                }
                var collected: [DiscreteMeasurementRecord] = []
                var cursor: String?
                for _ in 0..<25 {
                    let page = try await historyClient.getHealthHistoryMeasurements(
                        recordType: recordType,
                        start: nil,
                        end: nil,
                        cursor: cursor,
                        limit: 200
                    )
                    collected.append(contentsOf: page.items)
                    guard let next = page.nextCursor, !next.isEmpty else { break }
                    cursor = next
                }
                measurementRecords = collected.sorted { $0.startAt < $1.startAt }
                rawPoints = measurementRecords.compactMap { record in
                    guard let value = record.value,
                          let date = HealthHistoryDates.parseInstant(record.startAt) else { return nil }
                    let day = HealthHistoryDates.dayString(from: date, timeZone: .current)
                    return (day, value)
                }
            case .respiratoryRate, .wristTemperature:
                guard let historyClient else { throw APIError.network(URLError(.unsupportedURL)) }
                var collected: [OvernightVitalsRecord] = []
                var cursor: String?
                for _ in 0..<25 {
                    let page = try await historyClient.getHealthHistoryOvernightVitals(
                        start: nil,
                        end: nil,
                        cursor: cursor,
                        limit: 200
                    )
                    collected.append(contentsOf: page.items)
                    guard let next = page.nextCursor, !next.isEmpty else { break }
                    cursor = next
                }
                overnightRecords = collected.sorted { $0.wakeDate < $1.wakeDate }
                rawPoints = overnightRecords.compactMap { record in
                    if metric == .respiratoryRate {
                        guard let value = record.respiratoryRateMedianBreathsPerMin else { return nil }
                        return (record.wakeDate, value)
                    }
                    guard let value = record.wristTemperatureCelsius else { return nil }
                    return (record.wakeDate, value)
                }
            }

            allHistory = parseDatePoints(rawPoints)
            allSmoothedHistory = calculateSMA(points: allHistory, window: 7)
            updateTrend()
            loadStatus = allHistory.isEmpty ? .empty : .loaded
        } catch let error as APIError {
            if error.code == .healthSyncNotConfigured {
                self.error = "Apple Health history is not available on this server. Existing health sync remains available."
            } else if error.code == .forbidden {
                self.error = "Apple Health history request was not authorized by App Check"
            } else {
                self.error = metric.errorMessage
            }
            loadStatus = .failed
            print("[\(metric.chartLabel)HistoryVM] Error: \(error)")
        } catch {
            self.error = metric.errorMessage
            loadStatus = .failed
            print("[\(metric.chartLabel)HistoryVM] Error: \(error)")
        }
    }

    /// BradOS wrist-temperature deviation from the prior 28-night rolling
    /// median, shown separately from the absolute HealthKit reading.
    public var latestWristTemperatureDeviation: Double? {
        guard metric == .wristTemperature,
              let latest = overnightRecords.last,
              let value = latest.wristTemperatureCelsius else { return nil }
        let sourceKey = HealthHistoryOvernightReducer.wristBaselineSourceKey(
            sourceName: latest.sourceName,
            sourceBundle: latest.sourceBundle,
            deviceRevision: latest.wristTemperatureDeviceRevision
        ) ?? ""
        let prior = overnightRecords
            .filter { $0.wakeDate < latest.wakeDate }
            .compactMap { record -> NightlyTemperatureObservation? in
                guard let celsius = record.wristTemperatureCelsius else { return nil }
                let key = HealthHistoryOvernightReducer.wristBaselineSourceKey(
                    sourceName: record.sourceName,
                    sourceBundle: record.sourceBundle,
                    deviceRevision: record.wristTemperatureDeviceRevision
                ) ?? ""
                return NightlyTemperatureObservation(
                    wakeDate: record.wakeDate,
                    sourceKey: key,
                    celsius: celsius
                )
            }
        return HealthHistoryOvernightReducer.bradOSDeviation(
            currentCelsius: value,
            currentSourceKey: sourceKey,
            priorNights: prior
        )
    }

    public var wristTemperatureBaselineNightCount: Int {
        guard metric == .wristTemperature,
              let latest = overnightRecords.last else { return 0 }
        let sourceKey = HealthHistoryOvernightReducer.wristBaselineSourceKey(
            sourceName: latest.sourceName,
            sourceBundle: latest.sourceBundle,
            deviceRevision: latest.wristTemperatureDeviceRevision
        ) ?? ""
        let dates = Set(overnightRecords
            .filter { $0.wakeDate < latest.wakeDate && $0.wristTemperatureCelsius != nil }
            .filter {
                (HealthHistoryOvernightReducer.wristBaselineSourceKey(
                    sourceName: $0.sourceName,
                    sourceBundle: $0.sourceBundle,
                    deviceRevision: $0.wristTemperatureDeviceRevision
                ) ?? "") == sourceKey
            }
            .map(\.wakeDate))
        return min(dates.count, HealthHistoryOvernightReducer.baselineWindowNights)
    }

    private func updateTrend() {
        let recentPoints = Array(allSmoothedHistory.suffix(28))
        guard recentPoints.count >= 7 else {
            trendSlope = nil
            return
        }
        trendSlope = linearRegressionSlope(points: recentPoints)
    }
}

// MARK: - Sleep History ViewModel

@MainActor
@Observable
public class SleepHistoryViewModel {

    // MARK: - State

    public var allHistory: [SleepChartPoint] = []
    public var selectedRange: HealthChartRange = .sixMonths
    public var isLoading = false
    public var error: String?
    public private(set) var loadStatus: HealthDataLoadStatus = .idle

    private let apiClient: any APIClientProtocol

    public init(apiClient: any APIClientProtocol) {
        self.apiClient = apiClient
    }

    // MARK: - Computed

    public var history: [SleepChartPoint] {
        let calendar = sleepCalendar
        let today = calendar.startOfDay(for: Date())
        guard let cutoff = calendar.date(
            byAdding: .day,
            value: -(selectedRange.days - 1),
            to: today
        ) else { return [] }
        return allHistory.filter { point in
            let day = calendar.startOfDay(for: point.date)
            return day >= cutoff && day <= today
        }
    }

    public var currentEntry: SleepChartPoint? {
        allHistory.last
    }

    public var averageSleepHours: Double? {
        let recent = recentSevenDayEntries
        guard !recent.isEmpty else { return nil }
        return recent.map(\.totalHours).reduce(0, +) / Double(recent.count)
    }

    public var averageEfficiency: Double? {
        let recent = recentSevenDayEntries
        guard !recent.isEmpty else { return nil }
        return recent.map(\.efficiency).reduce(0, +) / Double(recent.count)
    }

    /// Total sleep hours as HealthMetricChartPoints for the smoothed line
    public var totalSleepPoints: [HealthMetricChartPoint] {
        history.map { HealthMetricChartPoint(date: $0.date, value: $0.totalHours) }
    }

    public var smoothedTotalSleep: [HealthMetricChartPoint] {
        let visibleDates = Set(totalSleepPoints.map(\.date))
        return rollingSevenDayAverage.filter { visibleDates.contains($0.date) }
    }

    public var chartYDomain: ClosedRange<Double> {
        let values = history.map(\.totalHours)
        let minVal = values.min() ?? 4
        let maxVal = values.max() ?? 10
        let padding = max((maxVal - minVal) * 0.1, 0.5)
        return max(0, minVal - padding)...(maxVal + padding)
    }

    private var sleepCalendar: Calendar {
        HealthHistoryDates.calendar(timeZone: .current)
    }

    private var recentSevenDayEntries: [SleepChartPoint] {
        guard let latestDate = allHistory.last?.date else { return [] }
        let calendar = sleepCalendar
        let end = calendar.startOfDay(for: latestDate)
        guard let start = calendar.date(byAdding: .day, value: -6, to: end) else { return [] }
        return allHistory.filter { point in
            let day = calendar.startOfDay(for: point.date)
            return day >= start && day <= end
        }
    }

    private var rollingSevenDayAverage: [HealthMetricChartPoint] {
        let calendar = sleepCalendar
        // Loading gives us one point per local day in ascending order.
        var first = 0
        var sum = 0.0
        return allHistory.enumerated().map { index, point in
            let end = calendar.startOfDay(for: point.date)
            let start = calendar.date(byAdding: .day, value: -6, to: end) ?? end
            sum += point.totalHours
            while first < index && allHistory[first].date < start {
                sum -= allHistory[first].totalHours
                first += 1
            }
            let average = sum / Double(index - first + 1)
            return HealthMetricChartPoint(date: point.date, value: average)
        }
    }

    // MARK: - Loading

    public func loadData() async {
        isLoading = true
        loadStatus = .loading
        error = nil
        defer { isLoading = false }

        do {
            let entries = try await apiClient.getSleepHistory(days: 365)
            let calendar = sleepCalendar
            let formatter = HealthHistoryDates.dateFormatter("yyyy-MM-dd", timeZone: calendar.timeZone)
            var pointsByDay: [Date: SleepChartPoint] = [:]

            for entry in entries {
                guard let date = formatter.date(from: entry.date) else { continue }
                let day = calendar.startOfDay(for: date)
                pointsByDay[day] = SleepChartPoint(
                    date: day,
                    totalHours: Double(entry.totalSleepMinutes) / 60.0,
                    coreHours: Double(entry.coreMinutes) / 60.0,
                    deepHours: Double(entry.deepMinutes) / 60.0,
                    remHours: Double(entry.remMinutes) / 60.0,
                    efficiency: entry.sleepEfficiency
                )
            }

            allHistory = pointsByDay.keys.sorted().compactMap { pointsByDay[$0] }
            loadStatus = allHistory.isEmpty ? .empty : .loaded
        } catch {
            self.error = "Failed to load sleep history"
            loadStatus = .failed
            print("Error: \(error)")
        }
    }
}
