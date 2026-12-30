import Foundation
import Testing
@testable import BradOSCore

@Suite("Equipment setup")
struct EquipmentSetupTests {
    private func setup(
        label: String? = "Arcadia",
        cues: [EquipmentSetupCue]? = nil
    ) -> EquipmentSetup {
        EquipmentSetup(
            schemaVersion: 1,
            revision: 3,
            equipmentLabel: label,
            cues: cues ?? [
                EquipmentSetupCue(id: "cue-pulley", label: "Pulley", value: "low mark"),
                EquipmentSetupCue(id: "cue-attachment", label: "Attachment", value: "rope"),
                EquipmentSetupCue(id: "cue-bench", label: "Bench", value: "flat")
            ],
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    @Test("decodes an exercise with an optional equipment setup and stable cue order")
    func decodesExerciseWithEquipmentSetup() throws {
        let json = """
        {
            "id": "exercise-cable-row",
            "name": "Cable Row",
            "weight_increment": 5.0,
            "is_custom": true,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-02T00:00:00Z",
            "equipment_setup": {
                "schema_version": 1,
                "revision": 2,
                "equipment_label": "Arcadia",
                "cues": [
                    {"id": "cue-pulley", "label": "Pulley", "value": "low mark"},
                    {"id": "cue-bench", "label": "Bench", "value": "flat"}
                ],
                "updated_at": "2026-01-02T00:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let exercise = try makeDecoder().decode(Exercise.self, from: json)

        #expect(exercise.equipmentSetup?.revision == 2)
        #expect(exercise.equipmentSetup?.equipmentLabel == "Arcadia")
        #expect(exercise.equipmentSetup?.cues.map(\.id) == ["cue-pulley", "cue-bench"])
    }

    @Test("old exercises without a setup decode with nil and old clients ignore new fields")
    func setupIsOptionalAndAdditive() throws {
        let oldJSON = """
        {
            "id": "exercise-old",
            "name": "Old Press",
            "weight_increment": 5.0,
            "is_custom": false,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-01T00:00:00Z"
        }
        """.data(using: .utf8)!
        let exercise = try makeDecoder().decode(Exercise.self, from: oldJSON)

        let encoded = try makeEncoder().encode(
            Exercise(
                id: "exercise-new",
                name: "Cable Row",
                weightIncrement: 5,
                isCustom: true,
                createdAt: Date(timeIntervalSince1970: 100),
                updatedAt: Date(timeIntervalSince1970: 200),
                equipmentSetup: setup()
            )
        )
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let encodedSetup = try #require(object["equipment_setup"] as? [String: Any])

        #expect(exercise.equipmentSetup == nil)
        #expect(encodedSetup["equipment_label"] as? String == "Arcadia")
        #expect(encodedSetup["schema_version"] as? Int == 1)

        let newJSON = """
        {
            "id": "exercise-new",
            "name": "Cable Row",
            "weight_increment": 5.0,
            "is_custom": true,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-02T00:00:00Z",
            "equipment_setup": {
                "schema_version": 1,
                "revision": 1,
                "equipment_label": "Arcadia",
                "cues": [],
                "updated_at": "2026-01-02T00:00:00Z"
            }
        }
        """.data(using: .utf8)!
        let legacy = try makeDecoder().decode(LegacyExercise.self, from: newJSON)
        #expect(legacy.id == "exercise-new")
        #expect(legacy.name == "Cable Row")
    }

    @Test("patch encoding sends explicit null to clear an optional label")
    func patchEncodingUsesSnakeCaseAndExplicitNull() throws {
        let patch = ExerciseEquipmentSetupPatch(
            expectedRevision: 4,
            equipmentLabel: nil,
            cues: [EquipmentSetupCue(id: "cue-1", label: "Pulley", value: "low mark")]
        )

        let data = try makeEncoder().encode(patch)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["expected_revision"] as? Int == 4)
        #expect(object["equipment_label"] is NSNull)
        #expect(object["cues"] != nil)
    }

    @Test("preview prioritizes the equipment label and first cue then summarizes extras")
    func previewPrioritizesText() {
        let presentation = EquipmentSetupPresentation(
            setup: setup(),
            freshness: .current
        )

        #expect(presentation.setup.previewLines == ["Arcadia", "Pulley: low mark · +2"])
        #expect(presentation.setup.oneLineCue == "Arcadia · low mark")
        #expect(presentation.setup.accessibilitySummary == "Arcadia, Pulley: low mark, Attachment: rope, Bench: flat")
        #expect(!presentation.isStale)
    }

    @Test("preview and accessibility summarize setups without an equipment label")
    func previewWithoutEquipmentLabel() {
        let value = setup(label: nil)

        #expect(value.previewLines == ["Pulley: low mark", "Attachment: rope · +1"])
        #expect(value.oneLineCue == "Pulley: low mark")
        #expect(value.hasVisibleContent)
    }

    @Test("empty setup content has no preview and is not marked stale when current")
    func emptyPreview() {
        let value = setup(label: "   ", cues: [])
        let presentation = EquipmentSetupPresentation(setup: value, freshness: .saved(Date(timeIntervalSince1970: 500)))

        #expect(!value.hasVisibleContent)
        #expect(value.previewLines.isEmpty)
        #expect(value.oneLineCue == nil)
        #expect(presentation.isStale)
    }

    @Test("validator trims fields, drops blank rows, and preserves cue identity and order")
    func validatorNormalizesDraft() throws {
        let result = EquipmentSetupValidator.validate(
            equipmentLabel: "  Arcadia  ",
            cues: [
                EquipmentSetupDraftCue(id: "blank", label: "  ", value: "\n"),
                EquipmentSetupDraftCue(id: "cue-b", label: " Bench ", value: " flat "),
                EquipmentSetupDraftCue(id: "cue-a", label: "Pulley", value: " low mark ")
            ]
        )

        let value = try result.get()
        #expect(value.equipmentLabel == "Arcadia")
        #expect(value.cues == [
            EquipmentSetupCue(id: "cue-b", label: "Bench", value: "flat"),
            EquipmentSetupCue(id: "cue-a", label: "Pulley", value: "low mark")
        ])
    }

    @Test("validator accepts all documented maximum lengths")
    func validatorAcceptsMaximumLimits() throws {
        let cues = (0..<8).map { index in
            EquipmentSetupDraftCue(
                id: "cue-\(index)",
                label: String(repeating: "L", count: 40),
                value: String(repeating: "V", count: 160)
            )
        }
        let result = EquipmentSetupValidator.validate(
            equipmentLabel: String(repeating: "E", count: 80),
            cues: cues
        )

        let value = try result.get()
        #expect(value.equipmentLabel?.count == 80)
        #expect(value.cues.count == 8)
    }

    @Test("validator rejects length, count, blank-half, duplicate, control, and empty input")
    func validatorRejectsInvalidDraft() {
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: String(repeating: "E", count: 81),
            cues: []
        ).failureMessage?.contains("80") == true)
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: "",
            cues: (0..<9).map { EquipmentSetupDraftCue(id: "cue-\($0)", label: "Pulley", value: "low") }
        ).failureMessage?.contains("8") == true)
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: "",
            cues: [EquipmentSetupDraftCue(id: "cue-1", label: String(repeating: "L", count: 41), value: "x")]
        ).failureMessage?.contains("40") == true)
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: "",
            cues: [EquipmentSetupDraftCue(id: "cue-1", label: "Pulley", value: String(repeating: "V", count: 161))]
        ).failureMessage?.contains("160") == true)
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: "",
            cues: [EquipmentSetupDraftCue(id: "cue-1", label: "Pulley", value: "  ")]
        ).failureMessage != nil)
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: "",
            cues: [
                EquipmentSetupDraftCue(id: "duplicate", label: "Pulley", value: "low"),
                EquipmentSetupDraftCue(id: "duplicate", label: "Pin", value: "4")
            ]
        ).failureMessage != nil)
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: "",
            cues: [EquipmentSetupDraftCue(id: "cue-1", label: "Pulley", value: "low\u{0000}mark")]
        ).failureMessage != nil)
        #expect(EquipmentSetupValidator.validate(
            equipmentLabel: "   ",
            cues: [EquipmentSetupDraftCue(id: "cue-1", label: " ", value: " ")]
        ).failureMessage?.contains("Add") == true)
    }

    @Test("suggestions cover common machine cues without prescribing values")
    func suggestionsIncludeCommonLabels() {
        let labels = EquipmentSetupSuggestion.labels

        #expect(EquipmentSetupSuggestion.equipmentName == "Equipment")
        #expect(labels.contains("Pulley"))
        #expect(labels.contains("Attachment"))
        #expect(labels.contains("Bench"))
        #expect(labels.contains("Back angle"))
        #expect(labels.contains("Seat angle"))
        #expect(labels.contains("Seat height"))
        #expect(labels.contains("Bench position"))
        #expect(labels.contains("Pin"))
        #expect(labels.contains("Position"))
        #expect(labels.contains("Notes"))
    }

    @Test("mock client enforces revisions and supports explicit clear by stable ID")
    func mockClientRevisionFlow() async throws {
        let mock = MockAPIClient()
        let exercise = Exercise(
            id: "exercise-cable-row",
            name: "Cable Row",
            weightIncrement: 5,
            isCustom: true,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        mock.mockExercises = [exercise]

        let created = try await mock.updateExerciseEquipmentSetup(
            id: exercise.id,
            patch: ExerciseEquipmentSetupPatch(
                expectedRevision: 0,
                equipmentLabel: "Arcadia",
                cues: [EquipmentSetupCue(id: "cue-1", label: "Pulley", value: "low mark")]
            )
        )
        #expect(created.id == exercise.id)
        #expect(created.equipmentSetup?.revision == 1)

        do {
            _ = try await mock.updateExerciseEquipmentSetup(
                id: exercise.id,
                patch: ExerciseEquipmentSetupPatch(expectedRevision: 0, equipmentLabel: "Stale", cues: [])
            )
            Issue.record("Expected a revision conflict")
        } catch let error as APIError {
            #expect(error.code == .conflict)
        }

        let cleared = try await mock.deleteExerciseEquipmentSetup(
            id: exercise.id,
            expectedRevision: 1
        )
        #expect(cleared.id == exercise.id)
        #expect(cleared.equipmentSetup == nil)
    }
}

private extension Result where Failure == EquipmentSetupValidationFailure {
    var failureMessage: String? {
        guard case .failure(let error) = self else { return nil }
        return error.message
    }
}

private struct LegacyExercise: Decodable {
    let id: String
    let name: String
    let weightIncrement: Double
    let isCustom: Bool
    let createdAt: Date
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case weightIncrement = "weight_increment"
        case isCustom = "is_custom"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}
