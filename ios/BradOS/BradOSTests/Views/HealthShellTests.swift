import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("Health pin editing")
@MainActor
struct HealthPinEditingTests {
    @Test("defaults keep weight, sleep, HRV, and resting heart rate in order")
    func defaultPinsMatchApprovedOrder() {
        let state = HealthPinEditorState(pins: HealthPinStore.defaultPins)

        #expect(state.pins == [.weight, .sleep, .hrv, .restingHeartRate])
        #expect(!state.unpinnedMetrics.contains(.weight))
        #expect(state.unpinnedMetrics.contains(.steps))
    }

    @Test("adding, removing, and reordering update the pin list")
    func addRemoveReorder() {
        var state = HealthPinEditorState(pins: [.weight, .sleep, .hrv, .restingHeartRate])

        state.add(.steps)
        #expect(state.pins.last == .steps)
        #expect(!state.unpinnedMetrics.contains(.steps))

        state.moveUp(.steps)
        #expect(state.pins == [.weight, .sleep, .hrv, .steps, .restingHeartRate])
        #expect(state.canMoveUp(.steps))
        #expect(state.canMoveDown(.steps))
        #expect(!state.canMoveUp(.weight))
        #expect(!state.canMoveDown(.restingHeartRate))

        state.moveDown(.weight)
        #expect(state.pins == [.sleep, .weight, .hrv, .steps, .restingHeartRate])

        state.remove(.hrv)
        #expect(state.pins == [.sleep, .weight, .steps, .restingHeartRate])
        #expect(state.unpinnedMetrics.contains(.hrv))
    }

    @Test("duplicate and non-pinnable values are ignored and reset restores defaults")
    func normalizeAndReset() {
        var state = HealthPinEditorState(pins: [.weight, .weight, .sleep])

        #expect(state.pins == [.weight, .sleep])

        state.add(.sleep)
        #expect(state.pins == [.weight, .sleep])

        state.remove(.weight)
        state.setPins(HealthPinStore.defaultPins)
        #expect(state.pins == [.weight, .sleep, .hrv, .restingHeartRate])
    }

    @Test("a pin editor can persist through the scoped store")
    func editedPinsPersistThroughStore() {
        let userDefaults = MockUserDefaults()
        let scope = HealthExplorerScope(installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b", apiEnvironment: "dev")
        let store = HealthPinStore(scope: scope, userDefaults: userDefaults)
        var state = HealthPinEditorState(pins: store.pins)

        state.remove(.sleep)
        state.add(.steps)
        store.setPins(state.pins)

        let reloaded = HealthPinStore(scope: scope, userDefaults: userDefaults)
        #expect(reloaded.pins == [.weight, .hrv, .restingHeartRate, .steps])

        let otherEnvironment = HealthPinStore(
            scope: HealthExplorerScope(
                installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
                apiEnvironment: "prod"
            ),
            userDefaults: userDefaults
        )
        #expect(otherEnvironment.pins == HealthPinStore.defaultPins)
    }
}

@Suite("Health Start actions")
@MainActor
struct HealthStartActionTests {
    @Test("start options open the existing lifting context")
    func liftingOpensExistingContext() {
        let appState = AppState()
        HealthStartActivity.lifting.open(in: appState)

        #expect(appState.rootDestination == .lifting)
        #expect(appState.isShowingLiftingContext)
        #expect(!appState.isShowingStretch)
        #expect(!appState.isShowingMeditation)
    }

    @Test("start options open stretching and meditation")
    func recoveryOptionsOpenExistingFlows() {
        let stretchState = AppState()
        HealthStartActivity.stretching.open(in: stretchState)
        #expect(stretchState.rootDestination == .stretch)

        let meditationState = AppState()
        HealthStartActivity.meditation.open(in: meditationState)
        #expect(meditationState.rootDestination == .meditation)
    }

    @Test("all start options have labels, icons, and identifiers")
    func optionsExposePresentation() {
        #expect(HealthStartActivity.allCases == [.lifting, .stretching, .meditation])
        for activity in HealthStartActivity.allCases {
            #expect(!activity.title.isEmpty)
            #expect(!activity.subtitle.isEmpty)
            #expect(!activity.iconName.isEmpty)
            #expect(activity.accessibilityIdentifier == "health.start.\(activity.rawValue)")
        }
    }
}

@Suite("Health category and range selection")
struct HealthSelectionTests {
    @Test("all categories and ranges expose stable visible labels")
    func categoriesAndRangesAreComplete() {
        #expect(HealthCategory.allCases == [.overview, .training, .recovery, .body, .cardio])
        #expect(HealthCategory.allCases.map(\.title) == ["Overview", "Training", "Recovery", "Body", "Cardio"])
        #expect(HealthTimeRange.allCases == [.oneWeek, .oneMonth, .threeMonths, .sixMonths, .oneYear])
        #expect(HealthTimeRange.allCases.map(\.title) == ["1W", "1M", "3M", "6M", "1Y"])
    }

    @Test("range bounds show inclusive reporting dates")
    func rangeBoundsDisplayInclusiveDates() throws {
        let timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let reportingDate = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: timeZone))
        let window = HealthRangeCalendar.window(for: .oneWeek, endingOn: reportingDate, timeZone: timeZone)

        #expect(window.current.startDay == "2026-12-23")
        #expect(window.current.endDay == "2026-12-29")
        #expect(window.current.dayCount == 7)
        #expect(window.displayLabel(locale: Locale(identifier: "en_US_POSIX")) == "Dec 23 – Dec 29, 2026")
    }
}

@Suite("Health explorer shell model")
@MainActor
struct HealthExplorerShellModelTests {
    private let timeZone = TimeZone(identifier: "America/New_York") ?? .gmt

    @Test("model starts on overview at 1M with the approved default pins")
    func modelDefaults() throws {
        let now = try fixedNow()
        let (model, _) = makeModel(now: now)

        #expect(model.selectedCategory == .overview)
        #expect(model.selectedRange == .oneMonth)
        #expect(model.pins == [.weight, .sleep, .hrv, .restingHeartRate])
        #expect(model.window.current.endDay == "2026-12-29")
        #expect(model.window.timeZone.identifier == timeZone.identifier)
    }

    @Test("switching categories retains range and loads category data")
    func categorySwitchesRetainRange() async throws {
        let now = try fixedNow()
        let (model, api) = makeModel(now: now)

        model.selectedRange = .oneYear
        model.selectedCategory = .training
        await model.load()

        #expect(model.selectedRange == .oneYear)
        #expect(model.trainingData != nil)
        #expect(model.loadedCategories.contains(.training))
        #expect(model.window.current.endDay == "2026-12-29")
        #expect(!api.capturedTrainingCalendarRequests.isEmpty)
        let requests = api.capturedTrainingCalendarRequests
        for request in requests {
            #expect(try daySpan(from: request.from, to: request.to) <= 185)
        }

        model.selectedCategory = .recovery
        await model.load()
        #expect(model.recoveryData != nil)
        #expect(model.selectedRange == .oneYear)

        model.selectedCategory = .body
        await model.load()
        #expect(model.bodyData != nil)

        model.selectedCategory = .cardio
        await model.load()
        #expect(model.cardioData != nil)

        model.selectedCategory = .overview
        await model.load()
        #expect(model.overviewData?.window.range == .oneYear)
        #expect(model.selectedRange == .oneYear)
    }

    @Test("pin edits persist per scope and reset without changing the range")
    func pinEditsPersistAndReset() async throws {
        let now = try fixedNow()
        let defaults = MockUserDefaults()
        let scope = HealthExplorerScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiEnvironment: "dev"
        )
        let api = makeExplorerAPI(now: now)
        let model = HealthExplorerModel(
            apiClient: api,
            scope: scope,
            userDefaults: defaults,
            timeZone: timeZone,
            now: { now }
        )

        model.selectedRange = .threeMonths
        model.setPins([.steps, .weight])

        #expect(model.pins == [.steps, .weight])
        #expect(model.selectedRange == .threeMonths)

        let reloaded = HealthExplorerModel(
            apiClient: api,
            scope: scope,
            userDefaults: defaults,
            timeZone: timeZone,
            now: { now }
        )
        #expect(reloaded.pins == [.steps, .weight])
        #expect(reloaded.selectedRange == .oneMonth)

        reloaded.resetPins()
        #expect(reloaded.pins == [.weight, .sleep, .hrv, .restingHeartRate])
    }

    @Test("range changes update displayed bounds and clear previous range data")
    func rangeChangeUpdatesBoundsAndClearsData() async throws {
        let now = try fixedNow()
        let (model, _) = makeModel(now: now)

        await model.load()
        #expect(model.overviewData != nil)
        #expect(model.window.current.startDay == "2026-11-30")
        #expect(model.window.current.endDay == "2026-12-29")

        model.selectedRange = .oneWeek
        #expect(model.overviewData == nil)
        #expect(model.window.current.startDay == "2026-12-23")
        #expect(model.window.current.endDay == "2026-12-29")

        await model.load()
        #expect(model.overviewData?.window.range == .oneWeek)
        #expect(model.overviewData?.window.current.startDay == "2026-12-23")
    }

    private func makeModel(now: Date) -> (HealthExplorerModel, MockAPIClient) {
        let defaults = MockUserDefaults()
        let api = makeExplorerAPI(now: now)
        let scope = HealthExplorerScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiEnvironment: "dev"
        )
        let model = HealthExplorerModel(
            apiClient: api,
            scope: scope,
            userDefaults: defaults,
            timeZone: timeZone,
            now: { now }
        )
        return (model, api)
    }

    private func makeExplorerAPI(now: Date) -> MockAPIClient {
        let api = MockAPIClient()
        api.mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: true,
            generation: 1,
            reportingTimeZone: timeZone.identifier,
            lastSuccessfulCommitAt: HealthHistoryDates.instantString(from: now),
            deletionPending: false,
            disconnectedAt: nil,
            groups: [:]
        )
        api.mockTrainingSummary = HealthExplorerMockData.makeTrainingSummary(now: now, timeZone: timeZone)
        api.mockTrainingCalendarEntries = HealthExplorerMockData.makeTrainingEntries(now: now, timeZone: timeZone)
        api.mockWeightHistory = HealthExplorerMockData.makeWeightHistory(now: now, timeZone: timeZone)
        api.mockCyclingVO2MaxHistory = HealthExplorerMockData.makeCyclingVO2MaxHistory(now: now)
        api.mockRecoveryBaseline = HealthExplorerMockData.makeRecoveryBaseline(now: now)
        return api
    }

    private func fixedNow() throws -> Date {
        let day = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: timeZone))
        return day.addingTimeInterval(12 * 3600)
    }

    private func daySpan(from start: String, to end: String) throws -> Int {
        let utc = TimeZone(secondsFromGMT: 0) ?? .gmt
        let startDate = try #require(HealthHistoryDates.parseDay(start, timeZone: utc))
        let endDate = try #require(HealthHistoryDates.parseDay(end, timeZone: utc))
        return Int(endDate.timeIntervalSince(startDate) / 86_400)
    }
}

@Suite("Health overview presentation")
struct HealthOverviewPresentationTests {
    private let timeZone = TimeZone(identifier: "America/New_York") ?? .gmt

    @Test("freshness labels distinguish fresh, stale, disabled, and backfilling")
    func freshnessLabels() throws {
        let syncedAt = try instant("2026-12-29T14:00:00Z")
        let fresh = HealthFreshness(
            state: .fresh,
            lastSyncedAt: syncedAt,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: timeZone.identifier,
            sourceSummary: "Apple Health"
        )
        #expect(HealthOverviewPresentation.freshnessTitle(fresh) == "Fresh")
        #expect(HealthOverviewPresentation.freshnessDetail(fresh, timeZone: timeZone)
            == "Last synced Dec 29, 9:00 AM · Apple Health")

        let stale = HealthFreshness(
            state: .stale,
            lastSyncedAt: syncedAt,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: timeZone.identifier,
            sourceSummary: "Apple Health"
        )
        #expect(HealthOverviewPresentation.freshnessTitle(stale) == "Stale")

        let disabled = HealthFreshness(
            state: .notEnrolled,
            lastSyncedAt: nil,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: timeZone.identifier,
            sourceSummary: "Apple Health"
        )
        #expect(HealthOverviewPresentation.freshnessTitle(disabled) == "Not enabled")

        let backfilling = HealthFreshness(
            state: .fresh,
            lastSyncedAt: syncedAt,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: timeZone.identifier,
            sourceSummary: "Apple Health",
            isBackfilling: true,
            backfillProgress: "3 windows"
        )
        #expect(HealthOverviewPresentation.freshnessTitle(backfilling) == "Fresh · Backfilling")
        #expect(HealthOverviewPresentation.freshnessDetail(backfilling, timeZone: timeZone)
            .hasPrefix("Backfill 3 windows"))
    }

    @Test("source row and training card expose complete accessibility labels")
    func accessibilityLabels() throws {
        let reportingDate = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: timeZone))
        let window = HealthRangeCalendar.window(for: .oneWeek, endingOn: reportingDate, timeZone: timeZone)
        let freshness = HealthFreshness(
            state: .fresh,
            lastSyncedAt: try instant("2026-12-29T14:00:00Z"),
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: timeZone.identifier,
            sourceSummary: "Apple Health"
        )
        let coverage = HealthDataCoverage(window: window, sources: [], overallState: .partial)
        let sourceLabel = HealthOverviewPresentation.sourceAccessibilityLabel(
            freshness: freshness,
            coverage: coverage,
            timeZone: timeZone
        )
        #expect(sourceLabel.contains("Fresh"))
        #expect(sourceLabel.contains("Partial coverage"))
        #expect(sourceLabel.contains("Opens Health Sync"))

        let summary = HealthTrainingSummaryData(
            currentStreak: 7,
            bestStreak: 12,
            periodCompleted: 5,
            periodEligible: 6,
            periodAdherencePercent: 83,
            last28DayCompleted: 12,
            last28DayResolved: 15,
            last28DayPercent: 80,
            pendingCount: 1,
            todayCredit: 0,
            isDelayed: false,
            todayDate: reportingDate,
            coverageStartDate: nil,
            verifiedThroughDate: nil,
            timeZoneIdentifier: timeZone.identifier,
            todayString: "2026-12-29"
        )
        let trainingLabel = HealthOverviewPresentation.trainingSummaryAccessibilityLabel(
            summary,
            window: window
        )
        #expect(trainingLabel.contains("Current streak 7 sessions"))
        #expect(trainingLabel.contains("5 of 6 scheduled sessions"))
        #expect(trainingLabel.contains("83%"))
        #expect(trainingLabel.contains("1 pending"))
        #expect(trainingLabel.contains("Opens Training"))
    }

    private func instant(_ value: String) throws -> Date {
        try #require(HealthHistoryDates.parseInstant(value))
    }
}
