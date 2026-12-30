import SwiftUI

/// A row-scoped dialog keeps actions attached to the selected exercise or set.
struct WatchWorkoutActions<Actions: View, Label: View>: View {
    @State private var isPresented = false
    private let title: String
    private let actions: () -> Actions
    private let label: () -> Label

    init(
        _ title: String,
        @ViewBuilder actions: @escaping () -> Actions,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.title = title
        self.actions = actions
        self.label = label
    }

    var body: some View {
        Button { isPresented = true } label: { label() }
            .confirmationDialog(title, isPresented: $isPresented, actions: actions)
    }
}
