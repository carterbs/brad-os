import UIKit
import BradOSCore
import Foundation
import Testing
import Vision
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

    @Test("keeps long linear barcode modules on physical pixel boundaries")
    func rendersLongLinearBarcodesAtDisplayScale() {
        let displayScale: CGFloat = 3
        let cases: [(String, BarcodeType)] = [
            (String(repeating: "A", count: 32), .code39),
            ("Ab" + String(repeating: "12c", count: 12) + "12", .code128),
        ]

        for width in [CGFloat(360), CGFloat(393)] {
            for (value, type) in cases {
                let image = BarcodeRenderer.generate(
                    value: value,
                    type: type,
                    size: CGSize(width: width, height: 140),
                    displayScale: displayScale
                )

                #expect(image?.cgImage != nil)
                #expect(image?.scale == displayScale)
                #expect(image?.size.width == width)
                #expect(image?.size.height == 140)
                #expect(image?.cgImage?.width == Int(width * displayScale))
                #expect(image?.cgImage?.height == 420)
            }
        }
    }

    @Test("decodes exact linear and QR payloads, including leading zeros")
    func decodesExactPayloads() throws {
        let cases: [(String, BarcodeType, VNBarcodeSymbology)] = [
            ("00A123", .code39, .code39),
            ("00123Abc", .code128, .code128),
            ("0009876", .qr, .qr),
        ]

        for (value, type, symbology) in cases {
            let image = try #require(BarcodeRenderer.generate(
                value: value,
                type: type,
                size: CGSize(width: 393, height: 200),
                displayScale: 3
            )?.cgImage)
            let request = VNDetectBarcodesRequest()
            request.symbologies = [symbology]
            try VNImageRequestHandler(cgImage: image).perform([request])
            #expect(request.results?.first?.payloadStringValue == value)
        }
    }
}
