import Foundation

@MainActor
public final class ExerciseEquipmentEditorViewModel: ObservableObject {
    public enum CueMoveDirection: Equatable {
        case up
        case down
    }

    @Published public var equipmentLabel: String
    @Published public var cues: [EquipmentSetupDraftCue]
    @Published public private(set) var savedSetup: EquipmentSetup?
    @Published public private(set) var conflictCurrentSetup: EquipmentSetup?
    @Published public private(set) var isSaving = false
    @Published public private(set) var isDeleting = false
    @Published public private(set) var validationMessage: String?
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var conflictMessage: String?

    public let exerciseId: String
    public let exerciseName: String

    private let apiClient: any ExerciseEquipmentSetupAPI
    private let cache: (any EquipmentSetupCaching)?
    private let now: () -> Date
    private let onConfirmedChange: (@MainActor (Exercise) -> Void)?

    public init(
        exerciseId: String,
        exerciseName: String,
        savedSetup: EquipmentSetup?,
        apiClient: any ExerciseEquipmentSetupAPI,
        cache: (any EquipmentSetupCaching)? = nil,
        now: @escaping () -> Date = Date.init,
        onConfirmedChange: (@MainActor (Exercise) -> Void)? = nil
    ) {
        self.exerciseId = exerciseId
        self.exerciseName = exerciseName
        self.savedSetup = savedSetup
        self.conflictCurrentSetup = nil
        self.apiClient = apiClient
        self.cache = cache
        self.now = now
        self.onConfirmedChange = onConfirmedChange
        self.equipmentLabel = savedSetup?.equipmentLabel ?? ""
        self.cues = (savedSetup?.cues ?? []).map { cue in
            EquipmentSetupDraftCue(id: cue.id, label: cue.label, value: cue.value)
        }
    }

    public convenience init(
        exercise: Exercise,
        apiClient: any ExerciseEquipmentSetupAPI,
        cache: (any EquipmentSetupCaching)? = nil,
        now: @escaping () -> Date = Date.init,
        onConfirmedChange: (@MainActor (Exercise) -> Void)? = nil
    ) {
        self.init(
            exerciseId: exercise.id,
            exerciseName: exercise.name,
            savedSetup: exercise.equipmentSetup,
            apiClient: apiClient,
            cache: cache,
            now: now,
            onConfirmedChange: onConfirmedChange
        )
    }

    public var isWorking: Bool { isSaving || isDeleting }
    public var savedRevision: Int { savedSetup?.revision ?? 0 }
    public var canDelete: Bool { savedSetup != nil }
    public var canAddCue: Bool { cues.count < EquipmentSetupValidator.maxCueCount }

    public func addCue(label: String = "") {
        guard !isWorking else { return }
        guard cues.count < EquipmentSetupValidator.maxCueCount else {
            validationMessage = "Use \(EquipmentSetupValidator.maxCueCount) cues or fewer."
            return
        }
        validationMessage = nil
        cues.append(EquipmentSetupDraftCue(label: label))
    }

    public func removeCue(id: String) {
        guard !isWorking else { return }
        cues.removeAll { $0.id == id }
        validationMessage = nil
    }

    public func moveCues(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !isWorking else { return }
        let moving = source.sorted().compactMap { index in
            cues.indices.contains(index) ? cues[index] : nil
        }
        let remaining = cues.enumerated()
            .filter { !source.contains($0.offset) }
            .map(\.element)
        let removedBeforeDestination = source.filter { $0 < destination }.count
        let insertionIndex = max(0, min(destination - removedBeforeDestination, remaining.count))
        var updated = remaining
        updated.insert(contentsOf: moving, at: insertionIndex)
        cues = updated
    }

    public func moveCue(id: String, direction: CueMoveDirection) {
        guard !isWorking, let index = cues.firstIndex(where: { $0.id == id }) else { return }
        let target = direction == .up ? index - 1 : index + 1
        guard cues.indices.contains(target) else { return }
        let cue = cues.remove(at: index)
        cues.insert(cue, at: target)
    }

    public func save() async -> Bool {
        guard !isWorking else { return false }
        clearMessages()
        guard let draft = validatedDraft() else { return false }

        isSaving = true
        defer { isSaving = false }
        do {
            let updated = try await apiClient.updateExerciseEquipmentSetup(
                id: exerciseId,
                patch: ExerciseEquipmentSetupPatch(
                    expectedRevision: savedRevision,
                    equipmentLabel: draft.equipmentLabel,
                    cues: draft.cues
                )
            )
            applyConfirmedExercise(updated)
            updateDraft(from: updated.equipmentSetup)
            return true
        } catch {
            await handleFailure(error)
            return false
        }
    }

    public func deleteSetup() async -> Bool {
        guard !isWorking, let savedSetup else { return false }
        clearMessages()
        isDeleting = true
        defer { isDeleting = false }
        do {
            let updated = try await apiClient.deleteExerciseEquipmentSetup(
                id: exerciseId,
                expectedRevision: savedSetup.revision
            )
            applyConfirmedExercise(updated)
            return true
        } catch {
            await handleFailure(error)
            return false
        }
    }

    public func reloadSavedSetup() async {
        guard !isWorking else { return }
        do {
            let latest = try await apiClient.getExercise(id: exerciseId)
            applyConfirmedExercise(latest)
            conflictCurrentSetup = latest.equipmentSetup
            conflictMessage = nil
        } catch {
            errorMessage = "Could not load the latest saved setup. \(error.displayMessage)"
        }
    }

    public func clearMessages() {
        validationMessage = nil
        errorMessage = nil
        conflictMessage = nil
        conflictCurrentSetup = nil
    }

    private func validatedDraft() -> ValidatedEquipmentSetupDraft? {
        switch EquipmentSetupValidator.validate(equipmentLabel: equipmentLabel, cues: cues) {
        case .success(let draft):
            return draft
        case .failure(let failure):
            validationMessage = failure.message
            return nil
        }
    }

    private func applyConfirmedExercise(_ exercise: Exercise) {
        savedSetup = exercise.equipmentSetup
        cache?.cache(exercise, verifiedAt: now())
        onConfirmedChange?(exercise)
    }

    private func updateDraft(from setup: EquipmentSetup?) {
        guard let setup else { return }
        equipmentLabel = setup.equipmentLabel ?? ""
        cues = setup.cues.map { cue in
            EquipmentSetupDraftCue(id: cue.id, label: cue.label, value: cue.value)
        }
    }

    private func handleFailure(_ error: Error) async {
        if let apiError = error as? APIError, apiError.code == .conflict {
            conflictMessage = "This setup changed on another device. Your draft was kept. Review the latest saved setup and save again."
            conflictCurrentSetup = nil
            do {
                let latest = try await apiClient.getExercise(id: exerciseId)
                applyConfirmedExercise(latest)
                conflictCurrentSetup = latest.equipmentSetup
            } catch {
                errorMessage = "Could not load the latest saved setup. Reconnect and try again."
            }
            return
        }
        errorMessage = error.displayMessage
    }
}
