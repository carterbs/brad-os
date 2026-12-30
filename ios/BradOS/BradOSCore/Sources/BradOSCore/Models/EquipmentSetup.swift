import Foundation

/// A user-entered equipment cue attached to one stable exercise ID.
public struct EquipmentSetupCue: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var label: String
    public var value: String

    public init(id: String, label: String, value: String) {
        self.id = id
        self.label = label
        self.value = value
    }
}

/// One reusable, revisioned equipment setup preset for an exercise.
public struct EquipmentSetup: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public var revision: Int
    public var equipmentLabel: String?
    public var cues: [EquipmentSetupCue]
    public var updatedAt: Date

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case revision
        case equipmentLabel = "equipment_label"
        case cues
        case updatedAt = "updated_at"
    }

    public init(
        schemaVersion: Int = 1,
        revision: Int,
        equipmentLabel: String?,
        cues: [EquipmentSetupCue],
        updatedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.equipmentLabel = equipmentLabel
        self.cues = cues
        self.updatedAt = updatedAt
    }

    public var hasVisibleContent: Bool {
        normalizedEquipmentLabel != nil || !visibleCues.isEmpty
    }

    /// Two-line prioritized preview for the workout card.
    public var previewLines: [String] {
        var lines: [String] = []
        if let label = normalizedEquipmentLabel {
            lines.append(label)
        }

        let cues = visibleCues
        if lines.count < 2, let first = cues.first {
            let remaining = cues.count - 1
            let text = cueText(first)
            let canShowAnotherCue = lines.isEmpty
            lines.append(canShowAnotherCue || remaining == 0 ? text : "\(text) · +\(remaining)")
        }

        if lines.count < 2, cues.count > 1 {
            let remaining = cues.count - 2
            let text = cueText(cues[1])
            lines.append(remaining > 0 ? "\(text) · +\(remaining)" : text)
        }
        return lines
    }

    /// Compact one-line cue suitable for the Watch workout context.
    public var oneLineCue: String? {
        let label = normalizedEquipmentLabel
        if let first = visibleCues.first {
            let cueValue = displayText(first.value)
            if let label {
                return cueValue.isEmpty ? label : "\(label) · \(cueValue)"
            }
            return cueText(first)
        }
        return label
    }

    /// VoiceOver summary that retains every cue label and value.
    public var accessibilitySummary: String {
        var parts: [String] = []
        if let label = normalizedEquipmentLabel {
            parts.append(label)
        }
        parts.append(contentsOf: visibleCues.map(cueText))
        return parts.joined(separator: ", ")
    }

    private var normalizedEquipmentLabel: String? {
        guard let equipmentLabel else { return nil }
        let trimmed = equipmentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : displayText(trimmed)
    }

    private var visibleCues: [EquipmentSetupCue] {
        cues.filter { cue in
            !displayText(cue.label).isEmpty && !displayText(cue.value).isEmpty
        }
    }

    private func cueText(_ cue: EquipmentSetupCue) -> String {
        "\(displayText(cue.label)): \(displayText(cue.value))"
    }

    private func displayText(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Editable draft cue that preserves cue identity while text changes.
public struct EquipmentSetupDraftCue: Identifiable, Equatable, Sendable {
    public let id: String
    public var label: String
    public var value: String

    public init(
        id: String = UUID().uuidString.lowercased(),
        label: String = "",
        value: String = ""
    ) {
        self.id = id
        self.label = label
        self.value = value
    }
}

public enum EquipmentSetupSuggestion {
    public static let equipmentName = "Equipment"
    public static let labels = [
        "Pulley",
        "Attachment",
        "Bench",
        "Back angle",
        "Seat angle",
        "Seat height",
        "Bench position",
        "Foot support",
        "Brace",
        "Pin",
        "Position",
        "Notes"
    ]
}

public struct ValidatedEquipmentSetupDraft: Equatable, Sendable {
    public let equipmentLabel: String?
    public let cues: [EquipmentSetupCue]

    public init(equipmentLabel: String?, cues: [EquipmentSetupCue]) {
        self.equipmentLabel = equipmentLabel
        self.cues = cues
    }
}

public struct EquipmentSetupValidationFailure: Error, Equatable, Sendable, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum EquipmentSetupValidator {
    public static let maxEquipmentLabelLength = 80
    public static let maxCueCount = 8
    public static let maxCueIDLength = 64
    public static let maxCueLabelLength = 40
    public static let maxCueValueLength = 160

    public static func validate(
        equipmentLabel: String,
        cues: [EquipmentSetupDraftCue]
    ) -> Result<ValidatedEquipmentSetupDraft, EquipmentSetupValidationFailure> {
        let label = equipmentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if label.count > maxEquipmentLabelLength {
            return .failure(EquipmentSetupValidationFailure(
                "Equipment name must be \(maxEquipmentLabelLength) characters or less."
            ))
        }
        if containsControlCharacters(label) {
            return .failure(EquipmentSetupValidationFailure(
                "Use plain text without control characters."
            ))
        }
        if cues.count > maxCueCount {
            return .failure(EquipmentSetupValidationFailure(
                "Use \(maxCueCount) cues or fewer."
            ))
        }

        var normalizedCues: [EquipmentSetupCue] = []
        var seenIDs = Set<String>()
        for cue in cues {
            let cueLabel = cue.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let cueValue = cue.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if cueLabel.isEmpty && cueValue.isEmpty {
                continue
            }
            if let failure = validateCue(
                cue,
                label: cueLabel,
                value: cueValue,
                seenIDs: &seenIDs
            ) {
                return .failure(failure)
            }
            normalizedCues.append(EquipmentSetupCue(id: cue.id, label: cueLabel, value: cueValue))
        }

        if label.isEmpty && normalizedCues.isEmpty {
            return .failure(EquipmentSetupValidationFailure(
                "Add an equipment name or at least one cue."
            ))
        }
        return .success(ValidatedEquipmentSetupDraft(
            equipmentLabel: label.isEmpty ? nil : label,
            cues: normalizedCues
        ))
    }

    private static func validateCue(
        _ cue: EquipmentSetupDraftCue,
        label: String,
        value: String,
        seenIDs: inout Set<String>
    ) -> EquipmentSetupValidationFailure? {
        if cue.id.isEmpty || cue.id.count > maxCueIDLength || containsControlCharacters(cue.id) {
            return EquipmentSetupValidationFailure("Cue identifier is invalid.")
        }
        guard seenIDs.insert(cue.id).inserted else {
            return EquipmentSetupValidationFailure("Cue identifiers must be unique.")
        }
        if label.isEmpty || value.isEmpty {
            return EquipmentSetupValidationFailure("Each cue needs both a label and a value.")
        }
        if label.count > maxCueLabelLength {
            return EquipmentSetupValidationFailure(
                "Cue label must be \(maxCueLabelLength) characters or less."
            )
        }
        if value.count > maxCueValueLength {
            return EquipmentSetupValidationFailure(
                "Cue value must be \(maxCueValueLength) characters or less."
            )
        }
        if containsControlCharacters(label) || containsControlCharacters(value) {
            return EquipmentSetupValidationFailure("Use plain text without control characters.")
        }
        return nil
    }

    private static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            let code = scalar.value
            return (code < 0x20 && code != 0x0A && code != 0x09) || code == 0x7F
        }
    }
}

/// Revision-aware request for PATCH /exercises/:id/equipment-setup.
public struct ExerciseEquipmentSetupPatch: Encodable, Equatable, Sendable {
    public let expectedRevision: Int
    public let equipmentLabel: String?
    public let cues: [EquipmentSetupCue]

    public init(expectedRevision: Int, equipmentLabel: String?, cues: [EquipmentSetupCue]) {
        self.expectedRevision = expectedRevision
        self.equipmentLabel = equipmentLabel
        self.cues = cues
    }

    private enum CodingKeys: String, CodingKey {
        case expectedRevision = "expected_revision"
        case equipmentLabel = "equipment_label"
        case cues
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(expectedRevision, forKey: .expectedRevision)
        if let equipmentLabel {
            try container.encode(equipmentLabel, forKey: .equipmentLabel)
        } else {
            try container.encodeNil(forKey: .equipmentLabel)
        }
        try container.encode(cues, forKey: .cues)
    }
}

public enum EquipmentSetupFreshness: Equatable, Sendable {
    case current
    case saved(Date)
}

public struct EquipmentSetupPresentation: Equatable, Sendable {
    public let setup: EquipmentSetup
    public let freshness: EquipmentSetupFreshness

    public init(setup: EquipmentSetup, freshness: EquipmentSetupFreshness) {
        self.setup = setup
        self.freshness = freshness
    }

    public var isStale: Bool {
        if case .saved = freshness { return true }
        return false
    }

    public var verificationDate: Date {
        if case .saved(let date) = freshness { return date }
        return setup.updatedAt
    }
}
