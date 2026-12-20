import Foundation

/// Type of barcode encoding
public enum BarcodeType: String, Codable, CaseIterable, Sendable {
    case code128
    case code39
    case qr

    public var displayName: String {
        switch self {
        case .code128: return "Code 128"
        case .code39: return "Code 39"
        case .qr: return "QR Code"
        }
    }
}

/// A membership barcode stored in the wallet
public struct Barcode: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var label: String
    public var value: String
    public var barcodeType: BarcodeType
    public var color: String
    public var sortOrder: Int
    public let createdAt: Date
    public var updatedAt: Date

    public enum CodingKeys: String, CodingKey {
        case id
        case label
        case value
        case barcodeType = "barcode_type"
        case color
        case sortOrder = "sort_order"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        label: String,
        value: String,
        barcodeType: BarcodeType,
        color: String,
        sortOrder: Int,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.label = label
        self.value = value
        self.barcodeType = barcodeType
        self.color = color
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - DTOs

/// Request body for POST /api/barcodes
public struct CreateBarcodeDTO: Encodable, Sendable {
    public let label: String
    public let value: String
    public let barcodeType: String
    public let color: String
    public let sortOrder: Int

    public enum CodingKeys: String, CodingKey {
        case label
        case value
        case barcodeType = "barcode_type"
        case color
        case sortOrder = "sort_order"
    }

    public init(label: String, value: String, barcodeType: BarcodeType, color: String, sortOrder: Int = 0) {
        self.label = label
        self.value = value
        self.barcodeType = barcodeType.rawValue
        self.color = color
        self.sortOrder = sortOrder
    }
}

/// Request body for PUT /api/barcodes/:id
public struct UpdateBarcodeDTO: Encodable, Sendable {
    public let label: String?
    public let value: String?
    public let barcodeType: String?
    public let color: String?
    public let sortOrder: Int?

    public enum CodingKeys: String, CodingKey {
        case label
        case value
        case barcodeType = "barcode_type"
        case color
        case sortOrder = "sort_order"
    }

    public init(
        label: String? = nil,
        value: String? = nil,
        barcodeType: BarcodeType? = nil,
        color: String? = nil,
        sortOrder: Int? = nil
    ) {
        self.label = label
        self.value = value
        self.barcodeType = barcodeType?.rawValue
        self.color = color
        self.sortOrder = sortOrder
    }
}

// MARK: - Mock Data

public extension Barcode {
    static let mockBarcodes: [Barcode] = [
        Barcode(
            id: "mock-barcode-1",
            label: "Gym",
            value: "657701658",
            barcodeType: .code128,
            color: "#E879F9",
            sortOrder: 0,
            createdAt: Date(),
            updatedAt: Date()
        ),
        Barcode(
            id: "mock-barcode-2",
            label: "Augusta County Library",
            value: "299990603327G",
            barcodeType: .code39,
            color: "#FACC15",
            sortOrder: 1,
            createdAt: Date(),
            updatedAt: Date()
        ),
    ]
}

public extension BarcodeType {
    /// Validates the exact payload without modifying it.
    func validationMessage(for value: String) -> String? {
        guard !value.isEmpty else { return "Enter a barcode value." }
        guard value.utf16.count <= 200 else { return "Use at most 200 characters." }
        switch self {
        case .code39:
            let allowed = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ -.$/+%")
            guard value.allSatisfy({ allowed.contains($0) }) else {
                return "Code 39 accepts uppercase A–Z, 0–9, spaces and - . $ / + %."
            }
        case .code128, .qr:
            if self == .qr && value.utf8.contains(0) {
                return "QR values cannot contain a null character."
            }
            guard value.unicodeScalars.allSatisfy({ $0.value <= 127 }) else {
                return "Use ASCII characters only."
            }
        }
        return nil
    }
}
