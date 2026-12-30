import SwiftUI
import BradOSCore

/// Compact editor for one exercise's reusable equipment setup.
struct EquipmentSetupEditorView: View {
    private enum FocusField: Hashable {
        case equipmentName
    }

    @StateObject private var viewModel: ExerciseEquipmentEditorViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: FocusField?
    @State private var showingDeleteConfirmation = false

    init(
        exerciseId: String,
        exerciseName: String,
        savedSetup: EquipmentSetup?,
        apiClient: any APIClientProtocol,
        cache: (any EquipmentSetupCaching)? = nil,
        onConfirmedChange: (@MainActor (Exercise) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: ExerciseEquipmentEditorViewModel(
            exerciseId: exerciseId,
            exerciseName: exerciseName,
            savedSetup: savedSetup,
            apiClient: apiClient as any ExerciseEquipmentSetupAPI,
            cache: cache,
            onConfirmedChange: onConfirmedChange
        ))
    }

    init(
        exercise: Exercise,
        apiClient: any APIClientProtocol,
        cache: (any EquipmentSetupCaching)? = nil,
        onConfirmedChange: (@MainActor (Exercise) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: ExerciseEquipmentEditorViewModel(
            exercise: exercise,
            apiClient: apiClient as any ExerciseEquipmentSetupAPI,
            cache: cache,
            onConfirmedChange: onConfirmedChange
        ))
    }

    var body: some View {
        NavigationStack {
            Form {
                equipmentNameSection
                cueSection
                if viewModel.canDelete {
                    deleteSection
                }
                statusSection
            }
            .stereoFormChrome()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Equipment Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar { toolbarContent }
            .alert("Delete Equipment Setup?", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Delete Setup", role: .destructive) {
                    Task {
                        if await viewModel.deleteSetup() {
                            dismiss()
                        }
                    }
                }
            } message: {
                Text("The exercise and workout history will stay unchanged.")
            }
            .interactiveDismissDisabled(viewModel.isWorking)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button("Cancel") {
                focusedField = nil
                dismiss()
            }
            .foregroundColor(Theme.interactivePrimary)
            .disabled(viewModel.isWorking)
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                focusedField = nil
                Task {
                    if await viewModel.save() {
                        dismiss()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if viewModel.isSaving {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(viewModel.isSaving ? "Saving..." : "Save")
                        .fontWeight(.semibold)
                }
            }
            .foregroundColor(Theme.interactivePrimary)
            .disabled(viewModel.isWorking)
            .accessibilityIdentifier("equipment-setup-save")
        }
        ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button("Done") {
                focusedField = nil
            }
        }
    }

    @ViewBuilder
    private var equipmentNameSection: some View {
        Section {
            TextField("Equipment name (optional)", text: $viewModel.equipmentLabel)
                .modifier(StereoFieldModifier())
                .focused($focusedField, equals: .equipmentName)
                .submitLabel(.done)
                .onSubmit { focusedField = nil }
                .accessibilityLabel("Equipment name")
                .accessibilityIdentifier("equipment-setup-name")
        } header: {
            Text("Equipment")
        } footer: {
            Text("Optional, up to 80 characters. A user-written name such as a trainer or bench.")
        }
    }

    @ViewBuilder
    private var cueSection: some View {
        Section {
            suggestionScroller

            if viewModel.cues.isEmpty {
                Text("No cues yet. Add a cue or choose a suggested label.")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(viewModel.cues.enumerated()), id: \.element.id) { index, cue in
                    EquipmentSetupCueEditorRow(
                        cue: cueBinding(for: cue),
                        index: index,
                        canMoveUp: index > 0,
                        canMoveDown: index < viewModel.cues.count - 1,
                        isDisabled: viewModel.isWorking,
                        onMoveUp: { viewModel.moveCue(id: cue.id, direction: .up) },
                        onMoveDown: { viewModel.moveCue(id: cue.id, direction: .down) },
                        onRemove: { viewModel.removeCue(id: cue.id) }
                    )
                }
            }

            Button {
                viewModel.addCue()
            } label: {
                Label("Add cue", systemImage: "plus")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.interactivePrimary)
                    .frame(minHeight: Theme.Dimensions.tapMin, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(!viewModel.canAddCue || viewModel.isWorking)
            .accessibilityIdentifier("equipment-add-cue")
        } header: {
            Text("Cues (\(viewModel.cues.count)/\(EquipmentSetupValidator.maxCueCount))")
        } footer: {
            Text("Labels up to 40 characters; values up to 160 characters. Completely blank cue rows are ignored.")
        }
    }

    @ViewBuilder
    private var suggestionScroller: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.space2) {
                ForEach(allSuggestions, id: \.self) { suggestion in
                    Button(suggestion) {
                        if suggestion == EquipmentSetupSuggestion.equipmentName {
                            focusedField = .equipmentName
                        } else {
                            viewModel.addCue(label: suggestion)
                        }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(
                        suggestion != EquipmentSetupSuggestion.equipmentName
                            && (!viewModel.canAddCue || viewModel.isWorking)
                    )
                    .accessibilityLabel(accessibilityLabel(for: suggestion))
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var deleteSection: some View {
        Section {
            Button(role: .destructive) {
                showingDeleteConfirmation = true
            } label: {
                HStack(spacing: Theme.Spacing.space2) {
                    if viewModel.isDeleting {
                        ProgressView()
                    }
                    Text(viewModel.isDeleting ? "Deleting..." : "Delete Equipment Setup")
                }
                .frame(minHeight: Theme.Dimensions.tapMin)
            }
            .disabled(viewModel.isWorking)
            .accessibilityIdentifier("equipment-delete-setup")
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if let validationMessage = viewModel.validationMessage {
            Section {
                Text(validationMessage)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.destructive)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("equipment-setup-validation-error")
            }
        }

        if let errorMessage = viewModel.errorMessage {
            Section {
                Text(errorMessage)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.destructive)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("equipment-setup-save-error")
            }
        }

        if let conflictMessage = viewModel.conflictMessage {
            Section {
                Text(conflictMessage)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("equipment-setup-conflict")
                if let savedSetup = viewModel.conflictCurrentSetup, savedSetup.hasVisibleContent {
                    Text("Current saved setup: \(savedSetup.accessibilitySummary)")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var allSuggestions: [String] {
        [EquipmentSetupSuggestion.equipmentName] + EquipmentSetupSuggestion.labels
    }

    private func accessibilityLabel(for suggestion: String) -> String {
        suggestion == EquipmentSetupSuggestion.equipmentName
            ? "Set equipment name"
            : "Add suggested cue \(suggestion)"
    }

    private func cueBinding(for cue: EquipmentSetupDraftCue) -> Binding<EquipmentSetupDraftCue> {
        Binding(
            get: {
                viewModel.cues.first(where: { $0.id == cue.id }) ?? cue
            },
            set: { updatedCue in
                guard let index = viewModel.cues.firstIndex(where: { $0.id == cue.id }) else { return }
                viewModel.cues[index] = updatedCue
            }
        )
    }
}

private struct EquipmentSetupCueEditorRow: View {
    @Binding var cue: EquipmentSetupDraftCue
    let index: Int
    let canMoveUp: Bool
    let canMoveDown: Bool
    let isDisabled: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space2) {
            VStack(spacing: Theme.Spacing.space2) {
                TextField("Cue label", text: $cue.label)
                    .modifier(StereoFieldModifier())
                    .disabled(isDisabled)
                    .accessibilityLabel("Cue \(index + 1) label")
                    .accessibilityIdentifier("equipment-cue-\(cue.id)-label")
                TextField("Cue value", text: $cue.value)
                    .modifier(StereoFieldModifier())
                    .disabled(isDisabled)
                    .accessibilityLabel("Cue \(index + 1) value")
                    .accessibilityIdentifier("equipment-cue-\(cue.id)-value")
            }

            cueMenu
        }
    }

    private var cueMenu: some View {
        Menu {
            Button(action: onMoveUp) {
                Label("Move up", systemImage: "arrow.up")
            }
            .disabled(!canMoveUp || isDisabled)

            Button(action: onMoveDown) {
                Label("Move down", systemImage: "arrow.down")
            }
            .disabled(!canMoveDown || isDisabled)

            Divider()

            Button(role: .destructive, action: onRemove) {
                Label("Remove cue", systemImage: "trash")
            }
            .disabled(isDisabled)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: Theme.Typography.iconMD))
                .foregroundColor(Theme.interactivePrimary)
                .frame(width: Theme.Dimensions.tapMin, height: Theme.Dimensions.tapMin)
        }
        .accessibilityLabel("Cue \(index + 1) actions")
        .accessibilityIdentifier("equipment-cue-\(cue.id)-menu")
    }
}
