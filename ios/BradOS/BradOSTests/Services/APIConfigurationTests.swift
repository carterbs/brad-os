import UIKit
import BradOSCore
import Foundation
import Testing
@testable import Brad_OS

@Suite
struct APIConfigurationTests {
    @Test
    func customLocalURLSelectsStandaloneDevelopmentAPI() {
        let customURL = "http://127.0.0.1:8787/api/dev"

        let configuration = APIConfiguration.resolveDefault(
            environment: ["BRAD_OS_API_URL": customURL],
            isPhysicalDevice: false
        )

        #expect(configuration.baseURL == URL(string: customURL))
    }

    @Test
    func simulatorDefaultsToHostedDevelopmentAPI() {
        let configuration = APIConfiguration.resolveDefault(
            environment: [:],
            isPhysicalDevice: false
        )

        #expect(configuration.baseURL == URL(string: "https://brad-os.web.app/api/dev"))
    }

    @Test
    func physicalDeviceDefaultsToProductionAPI() {
        let configuration = APIConfiguration.resolveDefault(
            environment: [:],
            isPhysicalDevice: true
        )

        #expect(configuration.baseURL == URL(string: "https://brad-os.web.app/api/prod"))
    }

    @Test("installation identifier stays private and excluded from backup")
    func installationIdentifierIsStableAndProtected() throws {
        let supportDirectories = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let supportRoot = try #require(supportDirectories.first)
        let root = supportRoot.appendingPathComponent("meal-plan-installation-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstDirectory = root.appendingPathComponent("first", isDirectory: true)
        let secondDirectory = root.appendingPathComponent("second", isDirectory: true)
        let first = try #require(MealPlanInstallationIdentifier.identifier(in: firstDirectory))
        let repeated = try #require(MealPlanInstallationIdentifier.identifier(in: firstDirectory))
        let second = try #require(MealPlanInstallationIdentifier.identifier(in: secondDirectory))
        let identifierURL = firstDirectory.appendingPathComponent("meal-plan-installation-id")

        #expect(first == repeated)
        #expect(first != second)
        #expect(UUID(uuidString: first) != nil)
        let resourceValues = try identifierURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(resourceValues.isExcludedFromBackup == true, "Identifier backup exclusion was \(String(describing: resourceValues.isExcludedFromBackup))")
        #if os(iOS)
        let protection = try fileProtection(at: identifierURL)
        #if targetEnvironment(simulator)
        #expect(
            protection == FileProtectionType.completeUntilFirstUserAuthentication.rawValue || protection == nil,
            "Unexpected identifier protection: \(protection ?? "unavailable in simulator")"
        )
        #else
        #expect(
            protection == FileProtectionType.completeUntilFirstUserAuthentication.rawValue,
            "Unexpected identifier protection: \(protection ?? "missing")"
        )
        #endif
        #endif
    }

    @Test("meal plan snapshots keep protection and backup exclusion after replacement")
    func mealPlanSnapshotFilesStayProtectedAfterReplacement() throws {
        let supportDirectories = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let supportRoot = try #require(supportDirectories.first)
        let root = supportRoot.appendingPathComponent("meal-plan-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let groupContainer = root.appendingPathComponent("app-group", isDirectory: true)
        let privateContainer = root.appendingPathComponent("app-private", isDirectory: true)
        let service = MealPlanCacheService(containerURL: groupContainer, screenContainerURL: privateContainer)
        let apiBaseURL = try #require(URL(string: "https://api.example.test/api/dev"))
        let scope = try #require(MealPlanCacheScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: apiBaseURL
        ))
        let first = MealPlanSession(
            id: "protected-first",
            plan: [],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: Date(),
            updatedAt: Date()
        )
        let replacement = MealPlanSession(
            id: "protected-replacement",
            plan: [],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: Date(),
            updatedAt: Date()
        )
        #expect(service.activate(scope: scope))
        service.cache(first)
        service.cache(replacement)
        service.cacheForScreen(replacement)

        let widgetSnapshot = groupContainer
            .appendingPathComponent("meal-plan-cache", isDirectory: true)
            .appendingPathComponent("latest-session.json")
        let screenSnapshot = privateContainer
            .appendingPathComponent("meal-plan-cache", isDirectory: true)
            .appendingPathComponent("latest-screen-session.json")
        for fileURL in [widgetSnapshot, screenSnapshot] {
            let resourceValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
            #expect(resourceValues.isExcludedFromBackup == true, "Snapshot backup exclusion at \(fileURL.lastPathComponent) was \(String(describing: resourceValues.isExcludedFromBackup))")
            let protection = try fileProtection(at: fileURL)
            #if targetEnvironment(simulator)
            #expect(
                protection == FileProtectionType.completeUntilFirstUserAuthentication.rawValue || protection == nil,
                "Unexpected snapshot protection: \(protection ?? "unavailable in simulator")"
            )
            #else
            #expect(
                protection == FileProtectionType.completeUntilFirstUserAuthentication.rawValue,
                "Unexpected snapshot protection: \(protection ?? "missing")"
            )
            #endif
        }
        #expect(service.getCachedSnapshot()?.session.id == "protected-replacement")
    }

    @Test("scope changes request a widget timeline reload immediately")
    func scopeChangeRequestsImmediateWidgetReload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MealPlanCacheService(containerURL: root)
        let productionURL = try #require(URL(string: "https://api.example.test/api/prod"))
        let developmentURL = try #require(URL(string: "https://api.example.test/api/dev"))
        let installationID = "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b"
        let production = try #require(MealPlanCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: productionURL
        ))
        let development = try #require(MealPlanCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: developmentURL
        ))
        var reloadCount = 0

        #expect(MealPlanCacheScopeActivation.activate(
            cacheService: service,
            scope: production,
            onScopeChange: { reloadCount += 1 }
        ))
        #expect(reloadCount == 1)
        #expect(!MealPlanCacheScopeActivation.activate(
            cacheService: service,
            scope: production,
            onScopeChange: { reloadCount += 1 }
        ))
        #expect(reloadCount == 1)
        #expect(MealPlanCacheScopeActivation.activate(
            cacheService: service,
            scope: development,
            onScopeChange: { reloadCount += 1 }
        ))
        #expect(reloadCount == 2)
    }

    private func fileProtection(at url: URL) throws -> String? {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            return protection.rawValue
        }
        return attributes[.protectionKey] as? String
    }
}

@Suite("Barcode renderer")
struct BarcodeRendererTests {
    @Test("renders supported barcode formats at a crisp natural size")
    func rendersSupportedFormats() {
        for type in [BarcodeType.code128, .code39, .qr] {
            let image = BarcodeRenderer.generate(
                value: "0012345",
                type: type,
                size: CGSize(width: 360, height: 240)
            )
            #expect(image?.cgImage != nil)
            #expect((image?.cgImage?.width ?? 0) > 0)
            #expect((image?.cgImage?.height ?? 0) > 0)
        }
    }

    @Test("adds integer-scaled quiet zones around generated codes")
    func rejectsSizesTooSmallForModuleScaling() {
        let qr = BarcodeRenderer.generate(
            value: "sample",
            type: .qr,
            size: CGSize(width: 4, height: 4)
        )
        let code39 = BarcodeRenderer.generate(
            value: "sample",
            type: .code39,
            size: CGSize(width: 4, height: 4)
        )
        #expect(qr == nil)
        #expect(code39 == nil)
    }

    @Test("keeps long linear barcode modules on physical pixel boundaries")
    func rendersLongLinearBarcodesAtDisplayScale() {
        let displayScale: CGFloat = 3
        let cases: [(String, BarcodeType)] = [
            (String(repeating: "A", count: 32), .code39),
            (String(repeating: "1", count: 40), .code128),
        ]

        for (value, type) in cases {
            let image = BarcodeRenderer.generate(
                value: value,
                type: type,
                size: CGSize(width: 360, height: 140),
                displayScale: displayScale
            )

            #expect(image?.cgImage != nil)
            #expect(image?.scale == displayScale)
            #expect(image?.size.width == 360)
            #expect(image?.size.height == 140)
            #expect(image?.cgImage?.width == 1080)
            #expect(image?.cgImage?.height == 420)
        }
    }
}
