import BradOSCore
import Testing
import Vision
@testable import Brad_OS

@Suite
struct BarcodeScannerSymbologyMapperTests {
    @Test
    func mapsSupportedScannerSymbologies() {
        #expect(BarcodeScannerSymbologyMapper.barcodeType(for: .code128) == .code128)
        #expect(BarcodeScannerSymbologyMapper.barcodeType(for: .code39) == .code39)
        #expect(BarcodeScannerSymbologyMapper.barcodeType(for: .qr) == .qr)
    }

    @Test
    func rejectsUnsupportedScannerSymbologies() {
        #expect(BarcodeScannerSymbologyMapper.barcodeType(for: .ean13) == nil)
    }
}
