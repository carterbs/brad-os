import SwiftUI

extension TrainingKind {
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .lift: return "dumbbell.fill"
        case .ride: return "bicycle"
        case .stretch: return "figure.flexibility"
        case .meditation: return "leaf.fill"
        }
    }

    var color: Color {
        switch self {
        case .lift: return Theme.lifting
        case .ride: return Theme.cycling
        case .stretch: return Theme.stretch
        case .meditation: return Theme.meditation
        }
    }
}

extension TrainingEntry {
    var isPaused: Bool { status == "paused" }

    var accessibilityStatus: String {
        isPaused ? "paused for vacation" : status
    }
}

enum TrainingDaySymbolState: Equatable {
    case missed
    case pending
    case paused(hasActual: Bool)
    case fulfilled
    case completed
    case planned
    case empty

    init(entries: [TrainingEntry]) {
        if entries.contains(where: { $0.status == "missed" }) {
            self = .missed
        } else if entries.contains(where: { $0.status == "pending" }) {
            self = .pending
        } else if entries.contains(where: \.isPaused) {
            self = .paused(hasActual: entries.contains(where: { $0.status == "completed" }))
        } else if entries.contains(where: { $0.status == "fulfilled" }) {
            self = .fulfilled
        } else if entries.contains(where: { $0.status == "planned" }) {
            self = .planned
        } else if entries.isEmpty {
            self = .empty
        } else {
            self = .completed
        }
    }
}

enum TrainingDayDetailPresentation {
    static func effect(for entries: [TrainingEntry]) -> String {
        if entries.contains(where: { $0.status == "missed" }) { return "Streak ended" }
        if entries.contains(where: { $0.status == "pending" }) { return "Pending" }
        let credit = entries.reduce(0) { $0 + $1.credit }
        if credit > 0 { return "+\(credit) to streak" }
        if entries.contains(where: \.isPaused) { return "Vacation · no streak effect" }
        if entries.contains(where: { $0.status == "planned" }) { return "Scheduled" }
        return "Streak unchanged"
    }

    static func subtitle(for entry: TrainingEntry) -> String {
        var parts: [String] = []
        if entry.isPaused {
            parts.append("Paused for vacation")
        } else if entry.status != "completed" {
            parts.append(entry.reason)
        } else if entry.credit > 0 {
            parts.append(entry.scheduledDate == nil ? "Extra " + entry.kind.rawValue : entry.kind.title)
            if let date = entry.scheduledDate, date != entry.date { parts.append("For \(date)") }
        }
        if let minutes = entry.minutes { parts.append("\(minutes) min") }
        return parts.joined(separator: " · ")
    }
}

struct TrainingDayCell: View {
    let number: String
    let entries: [TrainingEntry]
    let today: Bool
    let selected: Bool

    var body: some View {
        VStack(spacing: 2) {
            Text(number).font(Theme.Font.detail).fontWeight(today ? .bold : .medium)
                .underline(today).foregroundStyle(Theme.textPrimary)
            Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                GridRow { symbol(.lift); symbol(.ride) }
                GridRow { symbol(.stretch); symbol(.meditation) }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .contentShape(Rectangle())
        .background(selected ? Theme.Background.deep : Theme.Background.base)
        .overlay(alignment: .top) { Divider().overlay(Theme.divider) }
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.interactivePrimary, lineWidth: 1.5)
            }
        }
    }

    private func symbol(_ kind: TrainingKind) -> some View {
        let items = entries.filter { $0.kind == kind }
        let state = TrainingDaySymbolState(entries: items)
        return ZStack {
            switch state {
            case .missed:
                Image(systemName: "xmark").foregroundStyle(Theme.textPrimary)
            case .pending:
                Image(systemName: "clock").foregroundStyle(Theme.interactivePrimary)
            case .paused(let hasActual):
                if hasActual {
                    Image(systemName: kind.symbol)
                        .resizable().scaledToFit().foregroundStyle(kind.color)
                } else {
                    Image(systemName: "pause.circle").foregroundStyle(Theme.textSecondary)
                }
            case .fulfilled:
                Image(systemName: "arrow.right").foregroundStyle(Theme.interactivePrimary)
            case .planned:
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Theme.textSecondary, style: StrokeStyle(lineWidth: 1, dash: [2]))
                Image(systemName: kind.symbol).font(.system(size: 9)).foregroundStyle(Theme.textSecondary)
            case .completed:
                Image(systemName: kind.symbol)
                    .resizable().scaledToFit().foregroundStyle(kind.color)
            case .empty:
                EmptyView()
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .frame(width: 17, height: 16)
        .overlay(alignment: .bottomTrailing) {
            if items.count > 1 {
                Text("\(items.count)").font(Theme.Font.badge)
                    .foregroundStyle(Theme.textPrimary).background(Theme.Background.surface)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if case .paused(let hasActual) = state {
                if hasActual {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }
}

struct TrainingDayDetail: View {
    let label: String
    let entries: [TrainingEntry]
    let timeZone: String

    private var effect: String { TrainingDayDetailPresentation.effect(for: entries) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack {
                Text(label).font(Theme.Font.headline)
                Spacer()
                Text(effect).font(Theme.Font.tabActive).foregroundStyle(Theme.interactivePrimary)
            }
            if entries.isEmpty {
                Text("No activities").font(Theme.Font.subheadline).foregroundStyle(Theme.textSecondary)
            }
            ForEach(entries) { entry in
                Divider()
                row(entry)
            }
        }
        .foregroundStyle(Theme.textPrimary)
        .stereoSection()
        .background(Theme.Background.surface)
        .accessibilityIdentifier("training.dayDetail")
    }

    private func row(_ item: TrainingEntry) -> some View {
        HStack(spacing: Theme.Spacing.space3) {
            Group {
                if let time = item.time {
                    Text(time, style: .time)
                        .environment(\.timeZone, TimeZone(identifier: timeZone) ?? .current)
                } else {
                    Text("—")
                }
            }
            .font(Theme.Font.caption).foregroundStyle(Theme.textSecondary).frame(minWidth: 54, alignment: .leading)
            Image(systemName: item.kind.symbol).foregroundStyle(item.kind.color).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(Theme.Font.headline)
                Text(TrainingDayDetailPresentation.subtitle(for: item))
                    .font(Theme.Font.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            if item.credit > 0 {
                Text("+\(item.credit)").font(Theme.Font.tabActive).foregroundStyle(Theme.interactivePrimary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
