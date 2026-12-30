import Foundation

/// ViewModel for the Exercises list view
@MainActor
public class ExercisesViewModel: ObservableObject {
    // MARK: - Published State

    @Published public private(set) var exercisesState: LoadState<[Exercise]> = .idle
    @Published public private(set) var isCreating = false
    @Published public private(set) var deletingExerciseId: String?
    @Published public var createError: String?
    @Published public var deleteError: String?

    // MARK: - Form State

    @Published public var newExerciseName = ""
    @Published public var newWeightIncrement = "5"
    @Published public var formValidationError: String?

    // MARK: - Dependencies

    private let apiClient: APIClientProtocol
    private let cache: (any EquipmentSetupCaching)?

    public init(
        apiClient: APIClientProtocol,
        cache: (any EquipmentSetupCaching)? = nil
    ) {
        self.apiClient = apiClient
        self.cache = cache
    }

    // MARK: - Computed

    public var exercises: [Exercise] { exercisesState.data ?? [] }
    public var isLoading: Bool { exercisesState.isLoading }
    public var error: Error? { exercisesState.error }

    // MARK: - Actions

    public func loadExercises() async {
        exercisesState = .loading
        do {
            let exercises = try await apiClient.getExercises()
            cache?.cache(exercises, verifiedAt: Date())
            exercisesState = .loaded(exercises)
        } catch {
            exercisesState = .error(error)
        }
    }

    public func createExercise() async -> Bool {
        guard validateForm() else { return false }

        isCreating = true
        createError = nil

        do {
            let increment = Double(newWeightIncrement) ?? 5.0
            let newExercise = try await apiClient.createExercise(
                name: newExerciseName.trimmingCharacters(in: .whitespaces),
                weightIncrement: increment
            )

            // Append to local state
            if var current = exercisesState.data {
                current.append(newExercise)
                exercisesState = .loaded(current)
            }
            cache?.cache(newExercise, verifiedAt: Date())

            clearForm()
            isCreating = false
            return true
        } catch {
            createError = error.displayMessage
            isCreating = false
            return false
        }
    }

    public func deleteExercise(_ exercise: Exercise) async -> Bool {
        deletingExerciseId = exercise.id
        deleteError = nil

        do {
            try await apiClient.deleteExercise(id: exercise.id)

            // Remove from local state
            if var current = exercisesState.data {
                current.removeAll { $0.id == exercise.id }
                exercisesState = .loaded(current)
            }
            cache?.remove(exerciseId: exercise.id)

            deletingExerciseId = nil
            return true
        } catch {
            deleteError = error.displayMessage
            deletingExerciseId = nil
            return false
        }
    }

    /// Replace a confirmed exercise response without changing its stable identity.
    public func applyUpdatedExercise(_ exercise: Exercise) {
        guard var current = exercisesState.data,
              let index = current.firstIndex(where: { $0.id == exercise.id }) else {
            return
        }
        current[index] = exercise
        exercisesState = .loaded(current)
        cache?.cache(exercise, verifiedAt: Date())
    }

    // MARK: - Validation

    public func validateForm() -> Bool {
        formValidationError = nil

        let trimmedName = newExerciseName.trimmingCharacters(in: .whitespaces)

        if trimmedName.isEmpty {
            formValidationError = "Exercise name is required"
            return false
        }

        if trimmedName.count > 100 {
            formValidationError = "Exercise name must be 100 characters or less"
            return false
        }

        guard let increment = Double(newWeightIncrement), increment > 0 else {
            formValidationError = "Weight increment must be a positive number"
            return false
        }

        return true
    }

    // MARK: - Form Helpers

    public func clearForm() {
        newExerciseName = ""
        newWeightIncrement = "5"
        formValidationError = nil
        createError = nil
    }

    public func clearDeleteError() {
        deleteError = nil
    }
}

// MARK: - Preview Support

public extension ExercisesViewModel {
    /// Create a view model with mock data for previews
    static var preview: ExercisesViewModel {
        let viewModel = ExercisesViewModel(apiClient: MockAPIClient())
        viewModel.exercisesState = .loaded(Exercise.mockExercises)
        return viewModel
    }

    /// Create a view model simulating loading state
    static var loading: ExercisesViewModel {
        let viewModel = ExercisesViewModel(apiClient: MockAPIClient.withDelay(2.0))
        viewModel.exercisesState = .loading
        return viewModel
    }

    /// Create a view model simulating error state
    static var errorState: ExercisesViewModel {
        let viewModel = ExercisesViewModel(apiClient: MockAPIClient.failing())
        viewModel.exercisesState = .error(APIError.network(NSError(domain: "", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "Unable to connect to server"
        ])))
        return viewModel
    }

    /// Create a view model with no exercises (empty state)
    static var empty: ExercisesViewModel {
        let viewModel = ExercisesViewModel(apiClient: MockAPIClient.empty)
        viewModel.exercisesState = .loaded([])
        return viewModel
    }
}
