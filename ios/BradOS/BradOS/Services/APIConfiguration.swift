import Foundation
import BradOSCore

/// API configuration for different environments
struct APIConfiguration {
    let baseURL: URL

    var mealPlanCacheScope: MealPlanCacheScope? {
        guard let installationIdentifier = MealPlanInstallationIdentifier.currentIdentifier() else { return nil }
        return MealPlanCacheScope(installationIdentifier: installationIdentifier, apiBaseURL: baseURL)
    }

    var equipmentSetupCacheScope: EquipmentSetupCacheScope? {
        guard let installationIdentifier = MealPlanInstallationIdentifier.currentIdentifier() else { return nil }
        return EquipmentSetupCacheScope(
            installationIdentifier: installationIdentifier,
            apiBaseURL: baseURL
        )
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
            DebugLogger.info("Using custom API configuration", attributes: ["source": "APIConfiguration"])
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

/// A random, non-secret identifier stored only in this app installation's private container.
enum MealPlanInstallationIdentifier {
    private static let fileName = "meal-plan-installation-id"
    private static let lock = NSLock()

    static func currentIdentifier(fileManager: FileManager = .default) -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard let supportDirectory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return identifier(in: supportDirectory, fileManager: fileManager)
    }

    static func identifier(in directoryURL: URL, fileManager: FileManager = .default) -> String? {
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let fileURL = directoryURL.appendingPathComponent(fileName)
            if
                let data = try? Data(contentsOf: fileURL),
                let stored = String(data: data, encoding: .utf8),
                let identifier = UUID(uuidString: stored.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return securePrivateFile(fileURL, fileManager: fileManager)
                    ? identifier.uuidString.lowercased()
                    : nil
            }

            let identifier = UUID().uuidString.lowercased()
            try Data(identifier.utf8).write(
                to: fileURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return securePrivateFile(fileURL, fileManager: fileManager) ? identifier : nil
        } catch {
            return nil
        }
    }

    private static func securePrivateFile(_ url: URL, fileManager: FileManager) -> Bool {
        #if os(iOS)
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            let protection = attributes[.protectionKey]
            let hasExpectedProtection = (protection as? FileProtectionType) == .completeUntilFirstUserAuthentication
                || (protection as? String) == FileProtectionType.completeUntilFirstUserAuthentication.rawValue
            #if targetEnvironment(simulator)
            // The simulator accepts setAttributes but does not expose .protectionKey on readback.
            guard protection == nil || hasExpectedProtection else { return false }
            #else
            guard hasExpectedProtection else { return false }
            #endif
        } catch {
            return false
        }
        #endif
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
            let isExcluded = try mutableURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            return isExcluded == true
        } catch {
            return false
        }
    }
}
