import SwiftUI
import WatchConnectivity

struct WatchMorningRatingButton: View {
    @ObservedObject private var checkIn = WatchMorningCheckIn.shared

    var body: some View {
        if checkIn.answered != MorningPrompt.day(Date()) {
            Button {
                checkIn.open()
            } label: {
                Label("Check in", systemImage: "sunrise.fill")
            }
            .accessibilityIdentifier("morning-check-in")
        }
    }
}

struct WatchMorningRatingView: View {
    @ObservedObject var checkIn: WatchMorningCheckIn

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                Text("How do you feel?")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 3)
                ForEach(MorningRating.Level.allCases.reversed(), id: \.rawValue) { level in
                    Button {
                        checkIn.answer(level, session: WCSession.default)
                    } label: {
                        HStack {
                            Image(systemName: level.symbol)
                                .foregroundStyle(level.tint)
                                .frame(width: 23)
                            Text(level.title)
                            Spacer()
                        }
                    }
                    .accessibilityIdentifier("morning-rating-\(level.rawValue)")
                }
            }
        }
        .navigationTitle("Recovery")
    }
}

private extension MorningRating.Level {
    var title: String {
        switch self {
        case .excellent: "Excellent"
        case .good: "Good"
        case .okay: "Okay"
        case .tired: "Tired"
        case .exhausted: "Exhausted"
        }
    }

    var symbol: String {
        switch self {
        case .excellent: "sun.max.fill"
        case .good: "sun.haze.fill"
        case .okay: "cloud.sun.fill"
        case .tired: "cloud.fill"
        case .exhausted: "cloud.rain.fill"
        }
    }

    var tint: Color {
        switch self {
        case .excellent: .yellow
        case .good: .orange
        case .okay: .mint
        case .tired: .cyan
        case .exhausted: .indigo
        }
    }
}
