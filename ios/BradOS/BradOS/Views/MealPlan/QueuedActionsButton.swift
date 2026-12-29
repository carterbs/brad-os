import SwiftUI
import BradOSCore

/// Floating button that appears when queued actions exist, showing counts and allowing batch submit
struct QueuedActionsButton: View {
    @ObservedObject var viewModel: MealPlanViewModel

    var body: some View {
        if !viewModel.queuedActions.isEmpty {
            Button(action: {
                Task { await viewModel.submitQueuedActions() }
            }, label: {
                HStack(spacing: Theme.Spacing.space2) {
                    if viewModel.isSending {
                        ProgressView()
                            .tint(Theme.textOnAccent)
                    } else {
                        Image(systemName: "paperplane.fill")
                            .font(.system(.subheadline))
                    }
                    Text(buttonLabel)
                        .font(Theme.Font.button)

                    // Badge dot
                    Circle()
                        .fill(Theme.textOnAccent)
                        .frame(width: Theme.Dimensions.dotMD, height: Theme.Dimensions.dotMD)
                }
                .foregroundColor(Theme.textOnAccent)
                .padding(.horizontal, Theme.Spacing.space6)
                .padding(.vertical, Theme.Spacing.space2 + 2)
                .background(Theme.interactivePrimary)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.xl, style: .continuous))
            })
            .disabled(viewModel.isSending)
            .transition(.scale.combined(with: .opacity))
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: viewModel.queuedActions.isEmpty)
        }
    }

    private var buttonLabel: String {
        let swaps = viewModel.queuedActions.swapCount
        let removes = viewModel.queuedActions.removeCount
        var parts: [String] = []
        if swaps > 0 {
            parts.append("\(swaps) swap\(swaps == 1 ? "" : "s")")
        }
        if removes > 0 {
            parts.append("\(removes) remove\(removes == 1 ? "" : "s")")
        }
        return "Send \(parts.joined(separator: ", "))"
    }
}

#Preview("With Actions") {
    let vm = MealPlanViewModel.preview
    // Note: Can't easily set queuedActions in preview since it's a struct,
    // but the button won't show without actions queued
    QueuedActionsButton(viewModel: vm)
        .padding()
        .background(AppBackground().ignoresSafeArea())
        .preferredColorScheme(.light)
}
