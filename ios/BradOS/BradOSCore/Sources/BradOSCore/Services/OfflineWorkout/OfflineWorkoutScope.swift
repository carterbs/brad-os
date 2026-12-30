import Foundation

/// Installation, environment, account, and pairing boundary for offline workout data.
public struct OfflineWorkoutScope: Codable, Hashable, Sendable {
    public let installationId: String
    public let environment: String
    public let pairingEpoch: String
    public let accountId: String?

    public init?(
        installationId: String,
        environment: String,
        pairingEpoch: String,
        accountId: String? = nil
    ) {
        guard
            let normalizedInstallation = Self.normalizedIdentifier(installationId),
            let normalizedEnvironment = Self.normalizeEnvironment(environment),
            let normalizedPairing = Self.normalizedIdentifier(pairingEpoch)
        else {
            return nil
        }

        let normalizedAccount: String?
        if let accountId {
            let trimmed = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                normalizedAccount = nil
            } else {
                guard let identifier = Self.normalizedIdentifier(trimmed) else { return nil }
                normalizedAccount = identifier
            }
        } else {
            normalizedAccount = nil
        }

        self.installationId = normalizedInstallation
        self.environment = normalizedEnvironment
        self.pairingEpoch = normalizedPairing
        self.accountId = normalizedAccount
    }

    public init?(
        installationId: String,
        apiBaseURL: URL,
        pairingEpoch: String,
        accountId: String? = nil
    ) {
        guard let environment = Self.normalizeURL(apiBaseURL) else { return nil }
        self.init(
            installationId: installationId,
            environment: environment,
            pairingEpoch: pairingEpoch,
            accountId: accountId
        )
    }

    public var identifier: String {
        let account = accountId ?? ""
        let canonical = [
            "\(installationId.count):\(installationId)",
            "\(environment.count):\(environment)",
            "\(pairingEpoch.count):\(pairingEpoch)",
            "\(account.count):\(account)"
        ].joined(separator: "\n")
        return OfflineWorkoutDigest.sha256Hex(canonical)
    }

    public static func normalizeEnvironment(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512, !containsControlCharacter(trimmed) else {
            return nil
        }
        if let components = URLComponents(string: trimmed), let scheme = components.scheme {
            guard scheme.lowercased() == "http" || scheme.lowercased() == "https",
                  let url = components.url,
                  let normalized = normalizeURL(url) else {
                return nil
            }
            return normalized
        }
        guard trimmed.allSatisfy({ $0.isLetter || $0.isNumber || "._-/:".contains($0) }) else {
            return nil
        }
        return trimmed
    }

    private static func normalizeURL(_ url: URL) -> String? {
        guard
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host?.lowercased(),
            !host.isEmpty,
            components.user == nil,
            components.password == nil,
            components.query == nil,
            components.fragment == nil
        else {
            return nil
        }
        var normalized = components
        normalized.scheme = scheme
        normalized.host = host
        normalized.percentEncodedPath = normalizedPath(components.percentEncodedPath)
        return normalized.string
    }

    private static func normalizedPath(_ path: String) -> String {
        guard path.count > 1 else { return path }
        return String(path.reversed().drop(while: { $0 == "/" }).reversed())
    }

    private static func normalizedIdentifier(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128, !containsControlCharacter(trimmed) else {
            return nil
        }
        if let uuid = UUID(uuidString: trimmed) {
            return uuid.uuidString.lowercased()
        }
        return trimmed
    }

    private static func containsControlCharacter(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private enum CodingKeys: String, CodingKey {
        case installationId
        case installationIdentifier
        case environment
        case apiEnvironment
        case pairingEpoch
        case pairingId
        case accountId
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let installationIdValue = try values.decodeIfPresent(String.self, forKey: .installationId)
        let installationIdentifierValue = try values.decodeIfPresent(
            String.self,
            forKey: .installationIdentifier
        )
        let installation = installationIdValue ?? installationIdentifierValue ?? ""
        let environmentValue = try values.decodeIfPresent(String.self, forKey: .environment)
        let apiEnvironmentValue = try values.decodeIfPresent(String.self, forKey: .apiEnvironment)
        let environment = environmentValue ?? apiEnvironmentValue ?? ""
        let pairingValue = try values.decodeIfPresent(String.self, forKey: .pairingEpoch)
        let pairingIdValue = try values.decodeIfPresent(String.self, forKey: .pairingId)
        let pairing = pairingValue ?? pairingIdValue ?? ""
        let account = try values.decodeIfPresent(String.self, forKey: .accountId)
        guard let scope = OfflineWorkoutScope(
            installationId: installation,
            environment: environment,
            pairingEpoch: pairing,
            accountId: account
        ) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid offline workout scope"
            ))
        }
        self = scope
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(installationId, forKey: .installationId)
        try values.encode(environment, forKey: .environment)
        try values.encode(pairingEpoch, forKey: .pairingEpoch)
        try values.encodeIfPresent(accountId, forKey: .accountId)
    }
}
