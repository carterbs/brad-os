import Foundation

struct BradOSWatchComplicationSource: WatchComplicationTimelineSource {
    private let store: (any WatchPresentationStoring)?

    init(store: (any WatchPresentationStoring)? = nil) {
        if let store {
            self.store = store
        } else {
            self.store = WatchAppGroupPresentationStore()
        }
    }

    func timeline(at now: Date, calendar: Calendar, locale: Locale) -> WatchComplicationTimeline {
        let snapshot = store?.read().snapshot
        let initial = resolve(snapshot: snapshot, at: now, calendar: calendar, locale: locale)
        var entries = [
            WatchComplicationEntry(
                date: now,
                content: WatchComplicationContentMapper.make(from: initial, at: now)
            )
        ]
        var previous = initial
        var refreshDate: Date?
        for date in initial.timelineDates where date > now {
            let presentation = resolve(snapshot: snapshot, at: date, calendar: calendar, locale: locale)
            if refreshDate == nil { refreshDate = date }
            if presentation != previous {
                entries.append(
                    WatchComplicationEntry(
                        date: date,
                        content: WatchComplicationContentMapper.make(from: presentation, at: date)
                    )
                )
                previous = presentation
            }
        }
        return WatchComplicationTimeline(entries: entries, refreshDate: refreshDate)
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
