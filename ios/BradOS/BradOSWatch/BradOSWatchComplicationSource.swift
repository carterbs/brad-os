import Foundation

struct BradOSWatchComplicationSource: WatchComplicationTimelineSource {
    private let store: (any WatchPresentationStoring)?
    private let stepsReader: WatchHealthKitStepsReader

    init(
        store: (any WatchPresentationStoring)? = nil,
        stepsReader: WatchHealthKitStepsReader = WatchHealthKitStepsReader()
    ) {
        if let store {
            self.store = store
        } else {
            self.store = WatchAppGroupPresentationStore()
        }
        self.stepsReader = stepsReader
    }

    func timeline(
        at now: Date,
        calendar: Calendar,
        locale: Locale,
        includeSteps: Bool = true
    ) async -> WatchComplicationTimeline {
        let snapshot = store?.read().snapshot
        let initial = resolve(snapshot: snapshot, at: now, calendar: calendar, locale: locale)
        // A live workout should never wait on a HealthKit query to show a rest deadline.
        let showsSteps = includeSteps && !initial.isActiveState && !initial.isPrivacyRedacted
        let reading = showsSteps ? await stepsReader.read(at: now, calendar: calendar) : .unavailable
        var dates = Set(initial.timelineDates.filter { $0 > now })
        if showsSteps {
            dates.formUnion(stepBoundaryDates(now: now, calendar: calendar))
        }
        var refresh = dates.min()
        if showsSteps {
            let next = now.addingTimeInterval(WatchStepsComplicationPolicy.refreshInterval)
            refresh = min(refresh ?? next, next)
        }
        dates.insert(now)
        let entries = dates.sorted().map { date in
            let presentation = date == now
                ? initial
                : resolve(snapshot: snapshot, at: date, calendar: calendar, locale: locale)
            let idle = !presentation.isActiveState && !presentation.isPrivacyRedacted
            return WatchComplicationEntry(
                date: date,
                content: WatchComplicationContentMapper.make(from: presentation, at: date),
                stepsContent: includeSteps && idle ? WatchStepsComplicationContentFactory.make(
                    reading: calendar.isDate(date, inSameDayAs: now) ? reading : .unavailable,
                    glance: snapshot?.dailyGlance,
                    date: date,
                    calendar: calendar,
                    locale: locale
                ) : nil
            )
        }
        return WatchComplicationTimeline(entries: entries, refreshDate: refresh)
    }

    private func stepBoundaryDates(now: Date, calendar: Calendar) -> [Date] {
        var dates: [Date] = []
        for hour in [12, 18] {
            if let boundary = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: now),
               boundary > now,
               calendar.isDate(boundary, inSameDayAs: now) {
                dates.append(boundary)
            }
        }
        if let midnight = WatchLocalDate.nextMidnight(after: now, calendar: calendar) {
            dates.append(midnight)
        }
        return dates
    }

    private func resolve(
        snapshot: WatchPresentationSnapshot?,
        at date: Date,
        calendar: Calendar,
        locale: Locale
    ) -> WatchPresentation {
        let context = WatchPresentationReadContext(
            now: date,
            calendar: calendar,
            locale: locale,
            localAuthority: snapshot?.localAuthority
        )
        return WatchPresentationReadModel.resolve(snapshot: snapshot, context: context)
    }
}
