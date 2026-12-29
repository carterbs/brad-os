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
        return ZStack {
            if items.contains(where: { $0.status == "missed" }) {
                Image(systemName: "xmark").foregroundStyle(Theme.textPrimary)
            } else if items.contains(where: { $0.status == "pending" }) {
                Image(systemName: "clock").foregroundStyle(Theme.interactivePrimary)
            } else if let item = items.first {
                if item.status == "planned" {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Theme.textSecondary, style: StrokeStyle(lineWidth: 1, dash: [2]))
                    Image(systemName: kind.symbol).font(.system(size: 9)).foregroundStyle(Theme.textSecondary)
                } else if item.status == "fulfilled" {
                    Image(systemName: "arrow.right").foregroundStyle(Theme.interactivePrimary)
                } else {
                    Image(systemName: kind.symbol)
                        .resizable().scaledToFit().foregroundStyle(kind.color)
                }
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
    }
}

struct TrainingDayDetail: View {
    let label: String
    let entries: [TrainingEntry]
    let timeZone: String

    private var effect: String {
        if entries.contains(where: { $0.status == "missed" }) { return "Streak ended" }
        if entries.contains(where: { $0.status == "pending" }) { return "Pending" }
        let credit = entries.reduce(0) { $0 + $1.credit }
        if credit > 0 { return "+\(credit) to streak" }
        if entries.contains(where: { $0.status == "planned" }) { return "Scheduled" }
        return "Streak unchanged"
    }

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
        .daymarkSection()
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
                Text(subtitle(item)).font(Theme.Font.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            if item.credit > 0 {
                Text("+\(item.credit)").font(Theme.Font.tabActive).foregroundStyle(Theme.interactivePrimary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func subtitle(_ entry: TrainingEntry) -> String {
        var parts: [String] = []
        if entry.status != "completed" {
            parts.append(entry.reason)
        } else if entry.credit > 0 {
            parts.append(entry.scheduledDate == nil ? "Extra " + entry.kind.rawValue : entry.kind.title)
            if let date = entry.scheduledDate, date != entry.date { parts.append("For \(date)") }
        }
        if let minutes = entry.minutes { parts.append("\(minutes) min") }
        return parts.joined(separator: " · ")
    }
}
