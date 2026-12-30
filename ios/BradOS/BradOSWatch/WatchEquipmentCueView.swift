import SwiftUI

struct WatchEquipmentCueView: View {
    let cue: String?
    @State private var showingDetails = false

    private var normalizedCue: String? {
        WatchEquipmentCueFormatter.normalizedCue(cue)
    }

    var body: some View {
        if let normalizedCue {
            Button {
                showingDetails = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.caption2)
                    Text(normalizedCue)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Equipment setup")
            .accessibilityValue(normalizedCue)
            .accessibilityHint("Tap for details")
            .sheet(isPresented: $showingDetails) {
                WatchEquipmentCueDetailView(cue: normalizedCue)
            }
        }
    }
}

private struct WatchEquipmentCueDetailView: View {
    let cue: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Equipment setup")
                    .font(.headline)
                Text(cue)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.bordered)
            }
            .padding()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Equipment setup. \(cue)")
    }
}
