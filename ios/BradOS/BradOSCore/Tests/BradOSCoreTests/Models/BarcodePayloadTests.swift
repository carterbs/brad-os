import Testing
@testable import BradOSCore

@Suite("Barcode payload validation")
struct BarcodePayloadTests {
    @Test func code39PreservesExactCharacters() {
        #expect(BarcodeType.code39.validationMessage(for: "000ABC -.$/+%") == nil)
        for value in ["abc", "A*", "A_", "A\n", "é"] {
            #expect(BarcodeType.code39.validationMessage(for: value) != nil)
        }
    }

    @Test func otherFormatsAndLength() {
        #expect(BarcodeType.code128.validationMessage(for: " 001abc ") == nil)
        #expect(BarcodeType.qr.validationMessage(for: " 001abc ") == nil)
        #expect(BarcodeType.code128.validationMessage(for: "A\0B") == nil)
        #expect(BarcodeType.qr.validationMessage(for: "A\nB") == nil)
        #expect(BarcodeType.qr.validationMessage(for: "A\0B") != nil)
        #expect(BarcodeType.code128.validationMessage(for: "é") != nil)
        #expect(BarcodeType.qr.validationMessage(for: "é") != nil)
        #expect(BarcodeType.code39.validationMessage(for: "") != nil)
        #expect(BarcodeType.qr.validationMessage(for: String(repeating: "A", count: 201)) != nil)
    }
}
