import CryptoKit
import Foundation

/// Deterministic hashing and JSON coding shared by the offline workout protocol.
public enum OfflineWorkoutDigest {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    public static func canonicalJSONData<T: Encodable>(_ value: T) throws -> Data {
        try OfflineWorkoutWireCoding.makeEncoder().encode(value)
    }
}

/// WatchConnectivity message keys reserved for offline workout transfer payloads.
public enum OfflineWorkoutMessageKeys {
    public static let offlinePackage = "offlinePackage"
    public static let offlineOperations = "offlineOperations"
    public static let offlineCustody = "offlineCustody"
    public static let offlineReceipts = "offlineReceipts"
    public static let offlineHandoff = "offlineHandoff"
}

/// JSON coding for the additive camelCase offline workout protocol.
public enum OfflineWorkoutWireCoding {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        // Replay must submit identical operation instants before and after a
        // restart. Foundation's default ISO strategy drops fractional seconds.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let rawValue = try container.decode(String.self)
            guard let date = parseISO8601Date(rawValue) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 date"
                )
            }
            return date
        }
        return decoder
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try makeEncoder().encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }

    private static let dateParser = WireDateParser()

    public static func parseISO8601Date(_ rawValue: String) -> Date? {
        dateParser.parse(rawValue)
    }

    // Package reads can overlap. Only access the reused formatters under this lock.
    private final class WireDateParser: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional = ISO8601DateFormatter()
        private let standard = ISO8601DateFormatter()

        init() {
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            standard.formatOptions = [.withInternetDateTime]
        }

        func parse(_ value: String) -> Date? {
            lock.withLock {
                fractional.date(from: value) ?? standard.date(from: value)
            }
        }
    }
}
