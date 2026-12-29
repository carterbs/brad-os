import SwiftUI

struct TrainingConsistencyView: View {
    var initialSummary: TrainingSummary?
    @StateObject private var model = TrainingViewModel()
    @State private var range = TrainingRange.month
    @State private var anchor: Date?
    @State private var selected: Date?
    @State private var showInfo = false
    @Environment(\.dynamicTypeSize) private var typeSize
    private let dates = TrainingDates()
    private let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 0), count: 7)

    private var summary: TrainingSummary? { model.summary ?? initialSummary }
    private var today: Date { dates.parse(summary?.today ?? "") ?? Date() }
    private var focus: Date { anchor ?? today }
    private var first: Date { dates.start(focus, range) }
    private var last: Date { dates.end(focus, range) }
    private var day: Date { selected ?? today }
    private var selection: String { dates.key(day) }
    private var grouping: [String: [TrainingEntry]] {
        Dictionary(grouping: model.history?.entries ?? [], by: \.date)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space3) {
                if let summary {
                    metrics(summary)
                }
                Picker("Calendar range", selection: $range) {
                    ForEach(TrainingRange.allCases, id: \.self) { period in
                        Text(period.rawValue).tag(period)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: range) { _, _ in
                    if let selected { anchor = selected }
                }
                .padding(.horizontal, Theme.Spacing.space4)
                if model.failed {
                    ContentUnavailableView {
                        Label("Training unavailable", systemImage: "calendar")
                    } actions: {
                        Button("Try again") { Task { await load() } }
                    }
                } else if model.loading || model.history == nil {
                    ProgressView().padding()
                } else if let history = model.history {
                    periodHeader
                    if range == .week || range == .month {
                        calendarGrid
                        legend
                        TrainingDayDetail(
                            label: dates.label(day, "EEEE, MMMM d"),
                            entries: grouping[selection] ?? [],
                            timeZone: history.summary.timeZone
                        )
                    } else {
                        totals(history)
                    }
                }
            }
        }
        .background(Theme.Background.base.ignoresSafeArea())
        .navigationTitle("Training consistency")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar { Button("How streaks work", systemImage: "info.circle") { showInfo = true } }
        .alert("How streaks work", isPresented: $showInfo) {
            Button("Done", role: .cancel) {}
        } message: {
            Text("""
            Each lift or ride adds one. A missed session ends the streak. You have through the following day to train.
            Only resolved planned sessions count toward adherence. Stretching and meditation appear on your calendar.
            Paused vacation plans have no streak effect; any activity you record still counts normally.
            """)
        }
        .task(id: range.rawValue + (anchor.map(dates.key) ?? "")) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        await model.load(range: range, anchor: anchor)
    }

    private func metrics(_ data: TrainingSummary) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            VStack(alignment: .leading, spacing: 0) {
                Text("CURRENT STREAK").font(Theme.Font.badge).tracking(1)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(data.current)")
                        .font(Theme.Font.title)
                        .monospacedDigit()
                    Text(data.current == 1 ? "session" : "sessions").font(Theme.Font.subheadline)
                }
            }
            Spacer(minLength: Theme.Spacing.space3)
            VStack(alignment: .leading, spacing: 3) {
                LabeledContent("Best streak") { Text("\(data.best)").bold() }
                LabeledContent("Last 28 days") { Text(data.percent.map { "\($0)%" } ?? "—").bold() }
                Text("\(data.completed) of \(data.resolved) completed")
                    .foregroundStyle(Theme.textSecondary).font(Theme.Font.caption)
                if data.pending > 0 { Text(data.note).font(Theme.Font.caption) }
                if let paused = data.paused, paused > 0 {
                    Text("\(paused) paused for vacation")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .font(Theme.Font.subheadline)
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, Theme.Spacing.space5)
        .padding(.top, Theme.Spacing.space4)
    }

    private var periodTitle: String {
        switch range {
        case .month: return dates.label(first, "MMMM yyyy")
        case .week: return dates.label(first, "MMM d") + " – " + dates.label(last, "MMM d")
        default: return dates.label(first, "MMM yyyy") + " – " + dates.label(last, "MMM yyyy")
        }
    }

    private var periodHeader: some View {
        HStack(spacing: 0) {
            Text(periodTitle).font(Theme.Font.headline)
            Spacer()
            if !(first...last).contains(today) {
                Button("Today") { anchor = nil; selected = nil }.font(Theme.Font.footnote)
            }
            Button { move(-1) } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Previous period")
            Button { move(1) } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Next period")
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.leading, Theme.Spacing.space5)
        .padding(.trailing, Theme.Spacing.space2)
    }

    private func move(_ direction: Int) {
        let next = dates.shift(focus, direction * range.count, by: range.unit)
        anchor = next
        selected = next
    }

    private var calendarGrid: some View {
        let groups = grouping
        let start = dates.start(first, .week)
        return LazyVGrid(columns: columns, spacing: 0) {
            ForEach(Array(["M", "T", "W", "T", "F", "S", "S"].enumerated()), id: \.offset) { _, label in
                Text(label).font(Theme.Font.badge).foregroundStyle(Theme.textSecondary).padding(.bottom, 6)
            }
            ForEach(dates.days(start, last), id: \.self) { date in
                if date < first {
                    Color.clear.frame(height: 1)
                } else {
                    let key = dates.key(date)
                    let entries = groups[key] ?? []
                    Button { selected = date } label: {
                        TrainingDayCell(
                            number: String(Int(key.suffix(2)) ?? 0), entries: entries,
                            today: key == summary?.today, selected: key == selection
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        dates.label(date, "EEEE, MMMM d") + ", "
                            + entries.map { $0.kind.title + " " + $0.accessibilityStatus }.joined(separator: ", ")
                    )
                    .accessibilityAddTraits(key == selection ? .isSelected : [])
                    .accessibilityIdentifier("training.day.\(key)")
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.space2)
    }

    private var legend: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { legendItems }
            VStack(alignment: .leading) { legendItems }
        }
        .padding(.horizontal, Theme.Spacing.space2)
        .font(Theme.Font.caption)
        .foregroundStyle(Theme.textSecondary)
    }

    @ViewBuilder
    private var legendItems: some View {
        ForEach(TrainingKind.allCases, id: \.self) { kind in
            HStack(spacing: 3) {
                Image(systemName: kind.symbol).foregroundStyle(kind.color)
                Text(kind.title)
            }
            .fixedSize()
        }
        HStack(spacing: 3) {
            Image(systemName: "pause.circle").foregroundStyle(Theme.textSecondary)
            Text("Paused")
        }
        .fixedSize()
    }

    private func totals(_ history: TrainingCalendar) -> some View {
        let weekly = range == .quarter
        let values = weekly ? history.weekly : history.monthly
        return VStack(spacing: 0) {
            HStack {
                Text(weekly ? "Week of" : "Month").font(Theme.Font.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                ForEach(TrainingKind.allCases, id: \.self) { kind in
                    Image(systemName: kind.symbol).foregroundStyle(kind.color)
                        .frame(width: 42).accessibilityLabel(kind.title)
                }
                Color.clear.frame(width: 14, height: 1)
            }
            .padding(.bottom, 10)
            ForEach((0..<range.count).reversed(), id: \.self) { index in
                let date = dates.shift(first, index, by: range.unit)
                let key = String(dates.key(date).prefix(weekly ? 10 : 7))
                Divider()
                Button {
                    selected = (date...dates.end(date, weekly ? .week : .month)).contains(today) ? today : date
                    anchor = selected
                    range = weekly ? .week : .month
                } label: {
                    HStack {
                        Text(dates.label(date, weekly ? "MMM d" : "MMM yyyy")).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(TrainingKind.allCases, id: \.self) { kind in
                            Text("\(values[key]?[kind.rawValue] ?? 0)").frame(width: 42)
                                .accessibilityLabel("\(kind.title) \(values[key]?[kind.rawValue] ?? 0)")
                        }
                        Image(systemName: "chevron.right").font(.system(.caption)).frame(width: 14)
                    }
                    .font(Theme.Font.subheadline).monospacedDigit()
                    .frame(minHeight: 45)
                }
            }
            legend.padding(.top)
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, Theme.Spacing.space4)
    }
}
