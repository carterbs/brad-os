import AVFoundation
import BradOSCore
import SwiftUI
import Vision
import VisionKit

enum BarcodeScannerSymbologyMapper {
    static func barcodeType(for symbology: VNBarcodeSymbology) -> BarcodeType? {
        switch symbology {
        case .code128: return .code128
        case .code39: return .code39
        case .qr: return .qr
        default: return nil
        }
    }
}

struct BarcodeScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isUnavailable = false

    let onScan: (String, BarcodeType) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if isUnavailable || !DataScannerViewController.isSupported || !DataScannerViewController.isAvailable {
                    unavailableMessage
                } else {
                    BarcodeScannerRepresentable(
                        onScan: { value, type in
                            onScan(value, type)
                            dismiss()
                        },
                        onUnavailable: { isUnavailable = true }
                    )
                    .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle("Scan Barcode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { dismiss() }
                        .foregroundColor(Theme.interactivePrimary)
                }
            }
        }
    }

    private var unavailableMessage: some View {
        VStack(spacing: Theme.Spacing.space4) {
            Image(systemName: "camera.slash")
                .font(.largeTitle)
                .foregroundColor(Theme.textSecondary)
            Text("Camera scanning is unavailable. You can enter the barcode manually.")
                .font(.body)
                .foregroundColor(Theme.textPrimary)
                .multilineTextAlignment(.center)
            Button("Continue Manually") { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.interactivePrimary)
        }
        .padding(Theme.Spacing.space6)
    }
}

@MainActor
private struct BarcodeScannerRepresentable: UIViewControllerRepresentable {
    let onScan: (String, BarcodeType) -> Void
    let onUnavailable: () -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [
                .barcode(symbologies: [.code128, .code39, .qr])
            ],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        Task {
            do {
                try scanner.startScanning()
            } catch {
                onUnavailable()
            }
        }
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan, onUnavailable: onUnavailable)
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: (String, BarcodeType) -> Void
        private let onUnavailable: () -> Void

        init(onScan: @escaping (String, BarcodeType) -> Void, onUnavailable: @escaping () -> Void) {
            self.onScan = onScan
            self.onUnavailable = onUnavailable
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            _ = dataScanner
            _ = allItems
            guard let result = addedItems.compactMap(Self.scanResult(from:)).first else { return }
            onScan(result.value, result.type)
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            _ = dataScanner
            _ = error
            onUnavailable()
        }

        private static func scanResult(from item: RecognizedItem) -> (value: String, type: BarcodeType)? {
            guard case .barcode(let barcode) = item,
                  let value = barcode.payloadStringValue,
                  let type = BarcodeScannerSymbologyMapper.barcodeType(for: barcode.observation.symbology) else {
                return nil
            }
            return (value, type)
        }
    }
}
