import Foundation
import CryptoKit

/// API configuration for different environments
struct APIConfiguration {
    let baseURL: URL

    /// Stable, non-secret identifier for the effective API environment.
    /// The raw URL is never persisted with the wallet snapshot.
    var barcodeWalletEnvironmentScope: String? {
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else { return nil }

        let port = components.port ?? (scheme == "https" ? 443 : 80)
        let pathParts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true)
        let normalizedPath = pathParts.isEmpty ? "/" : "/" + pathParts.joined(separator: "/")
        let canonicalEnvironment = "\(scheme)://\(host):\(port)\(normalizedPath)"
        let digest = SHA256.hash(data: Data(canonicalEnvironment.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Debug Flag
    // Set to true to use dev API on physical device for testing
    private static let forceDevAPIOnPhysicalDevice = false

    /// Hosted API base URLs
    private static let devHostedAPIURL = "https://brad-os.web.app/api/dev"
    private static let prodHostedAPIURL = "https://brad-os.web.app/api/prod"
    private static let syntheticQAURL: URL = {
        guard let url = URL(string: "https://synthetic.invalid/api/dev") else {
            preconditionFailure("Invalid synthetic QA API base URL")
        }
        return url
    }()

    /// Whether we're running on a physical device (not simulator)
    private static var isPhysicalDevice: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    /// Default configuration based on build settings
    static var `default`: APIConfiguration {
        #if DEBUG
        return resolveDefault(
            environment: ProcessInfo.processInfo.environment,
            isPhysicalDevice: isPhysicalDevice,
            syntheticQAEnabled: SyntheticQAConfiguration.isEnabled
        )
        #else
        let urlString = prodHostedAPIURL
        DebugLogger.info("Using PROD: \(urlString)", attributes: ["source": "APIConfiguration"])
        guard let url = URL(string: urlString) else {
            fatalError("Invalid API base URL: \(urlString)")
        }
        return APIConfiguration(baseURL: url)
        #endif
    }

    /// Resolve debug configuration, including an optional standalone local API.
    static func resolveDefault(
        environment: [String: String],
        isPhysicalDevice: Bool,
        syntheticQAEnabled: Bool = false
    ) -> APIConfiguration {
        if syntheticQAEnabled {
            DebugLogger.info("Using in-process synthetic QA fixtures", attributes: ["source": "APIConfiguration"])
            return APIConfiguration(baseURL: syntheticQAURL)
        }

        if let envURL = environment["BRAD_OS_API_URL"] {
            DebugLogger.info("Using custom API environment", attributes: ["source": "APIConfiguration"])
            guard let url = URL(string: envURL) else {
                fatalError("Invalid custom API URL")
            }
            return APIConfiguration(baseURL: url)
        }

        if isPhysicalDevice && !forceDevAPIOnPhysicalDevice {
            let urlString = prodHostedAPIURL
            DebugLogger.info("Using PROD (physical device): \(urlString)", attributes: ["source": "APIConfiguration"])
            guard let url = URL(string: urlString) else {
                fatalError("Invalid API base URL: \(urlString)")
            }
            return APIConfiguration(baseURL: url)
        } else if isPhysicalDevice && forceDevAPIOnPhysicalDevice {
            let urlString = devHostedAPIURL
            DebugLogger.warn("FORCED DEV on physical device: \(urlString)", attributes: ["source": "APIConfiguration"])
            guard let url = URL(string: urlString) else {
                fatalError("Invalid API base URL: \(urlString)")
            }
            return APIConfiguration(baseURL: url)
        } else {
            let urlString = devHostedAPIURL
            DebugLogger.info("Using DEV (simulator): \(urlString)", attributes: ["source": "APIConfiguration"])
            guard let url = URL(string: urlString) else {
                fatalError("Invalid API base URL: \(urlString)")
            }
            return APIConfiguration(baseURL: url)
        }
    }
}
