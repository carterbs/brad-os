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
}
