import Foundation
import BradOSCore

extension SyntheticFixtureStore {
    func cyclingResponse(method: String, path: String) throws -> any Encodable {
        switch (method, path) {
        case ("GET", "/cycling/sync"):
            return cyclingSyncStatus
        case ("POST", "/cycling/sync"):
            let timestamp = ISO8601DateFormatter().string(from: Date())
            cyclingSyncStatus = CyclingSyncStatus(
                lastAttemptAt: timestamp,
                lastOutcome: "success",
                lastError: nil,
                lastSuccessfulImportAt: timestamp,
                historyState: "available"
            )
            return CyclingSyncResponse(
                imported: 2,
                skipped: 1,
                message: "Imported 2 activities, skipped 1 (synthetic fixture)."
            )
        default:
            throw URLError(.unsupportedURL)
        }
    }
}
