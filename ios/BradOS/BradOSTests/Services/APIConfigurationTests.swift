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

    @Test
    func barcodeWalletScopeTracksEffectiveEnvironmentWithoutPersistingURL() {
        guard let devURL = URL(string: "https://brad-os.web.app/api/dev/"),
              let normalizedDevURL = URL(string: "https://BRAD-OS.web.app:443/api/dev"),
              let productionURL = URL(string: "https://brad-os.web.app/api/prod") else {
            Issue.record("Could not create API scope fixture URLs")
            return
        }

        let devScope = APIConfiguration(baseURL: devURL).barcodeWalletEnvironmentScope
        let normalizedScope = APIConfiguration(baseURL: normalizedDevURL).barcodeWalletEnvironmentScope
        let productionScope = APIConfiguration(baseURL: productionURL).barcodeWalletEnvironmentScope

        #expect(devScope?.count == 64)
        #expect(devScope == normalizedScope)
        #expect(devScope != productionScope)
        #expect(devScope?.contains("dev") == false)
    }

    @Test
    func barcodeWalletScopeRejectsURLsThatCouldContainCredentials() {
        guard let url = URL(string: "https://synthetic-user:synthetic-secret@example.test/api/dev?token=synthetic") else {
            Issue.record("Could not create credential-bearing API fixture URL")
            return
        }

        #expect(APIConfiguration(baseURL: url).barcodeWalletEnvironmentScope == nil)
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
